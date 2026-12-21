import UIKit
import Darwin
import SwiftUI
import Combine
import AVKit
import AVFoundation
import Network
import NetworkExtension
import Compression
import AppIntents
import CoreLocation
import CoreBluetooth
import CoreImage
import WebKit
import CommonCrypto
import PhotosUI
import ImageIO
import UniformTypeIdentifiers
import Security

final class ReceiverViewController: UIViewController, CLLocationManagerDelegate {
    private let receiver = NativeReceiver()
    private let antBMS = ANTBMSController()
    private let bluetooth = BLEBootstrap()
    private let sameDevice = SameDeviceProbe()
    private let transportProbe = DirectAccessoryTransport()
    private let controlBrowser = CarPlayControlBrowser()
    private let receiverBrowser = TDSCarKitReceiverBrowser()
    private let receiverPicker = UIButton(type: .system)
    private var remoteTarget: TDSCarKitReceiverBrowser.Target?
    private let modeControl = UISegmentedControl(items: [CWL("接收其他设备"), CWL("本机 CarPlay"), CWL("投送到 iPad")])
    private let nameField = UITextField()
    private let ipField = UITextField()
    private let ssidField = UITextField()
    private let passwordField = UITextField()
    private var passwordLoadedForSSID: String?
    private let channelField = UITextField()
    private let openNetworkSwitch = UISwitch()
    private enum SoundOutput: Int, CaseIterable {
        // Retain the persisted values so the existing Wi-Fi preference survives this change.
        case carWithin = 0, phone = 1, browser = 2

        var title: String { [CWL("在接收设备上播放"), CWL("由 iPhone 输出"), CWL("随画面传输（Wi-Fi）")][rawValue] }

        var explanation: String {
            switch self {
            case .carWithin: return CWL("声音由当前接收设备播放，例如 iPad 的扬声器。")
            case .phone: return CWL("用 iPhone 当前的声音输出。想让车机出声，请先配对并选中车机蓝牙。")
            case .browser: return CWL("由接收画面的设备播放。画面自动播放后，若网页提示「开启声音」，点一下即可。")
            }
        }
    }
    private var selectedSoundOutput: SoundOutput = {
        let defaults = UserDefaults.standard
        let receivesOnPad = UIDevice.current.userInterfaceIdiom == .pad
        // 按 iOS 系统版本给默认值（不是机型）：
        // iOS 16 及以下「由 iPhone 输出」会在媒体协商阶段断开投屏 → 默认「随画面传输（Wi-Fi）」；
        // iOS 17 及以上默认「由 iPhone 输出」（蓝牙耳机/扬声器更自然）。
        let modernOS = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 17
        let legacy: SoundOutput = receivesOnPad && (defaults.object(forKey: "speakerAudio") as? Bool ?? true)
            ? .carWithin : (modernOS ? .phone : .browser)
        let saved = (defaults.object(forKey: "soundOutput") as? Int).flatMap(SoundOutput.init(rawValue:)) ?? legacy
        // 一次性迁移只针对老系统：iOS 16 及以下把旧默认「由 iPhone 输出」迁到「随画面传输」。
        if !modernOS, !defaults.bool(forKey: "soundOutputMigratedToBrowser") {
            defaults.set(true, forKey: "soundOutputMigratedToBrowser")
            if saved == .phone {
                defaults.set(SoundOutput.browser.rawValue, forKey: "soundOutput")
                return .browser
            }
        }
        if saved == .carWithin && !receivesOnPad {
            defaults.set(SoundOutput.phone.rawValue, forKey: "soundOutput")
            return .phone
        }
        return saved
    }()
    private var receivesAudioFromAnotherDevice: Bool { modeControl.selectedSegmentIndex == 0 }
    private var soundOutput: SoundOutput {
        // 仪表 Wi-Fi 模式（极核/台铃/九号/春风/摩托）保留用户的「随画面传输」选择，不再强制「由 iPhone 输出」。
        if outputMode == .carLife || outputMode == .airPlay { return .phone }
        if selectedSoundOutput == .carWithin && !receivesAudioFromAnotherDevice { return .phone }
        if selectedSoundOutput == .browser && !videoOutputSwitch.isOn && outputMode == .browser { return .phone }
        return selectedSoundOutput
    }
    private let videoOutputSwitch = UISwitch()
    /// 1.6.15：默认关闭的副屏纯地图开关。
    private let browserMapSwitch = UISwitch()
    /// 后台保活方式：音频（省电，默认）/ 画中画（更稳，本地预览降到 2 FPS）。
    private enum BackgroundSurvival: Int { case audio = 0, pictureInPicture = 1 }
    private var backgroundSurvivalMode = BackgroundSurvival(
        rawValue: UserDefaults.standard.integer(forKey: "backgroundSurvivalMode")) ?? .audio
    private let backgroundSurvivalControl = ChoiceMenu(items: [CWL("音频（省电）"), CWL("画中画（更稳）")])
    private let videoOutputPortField = UITextField()
    private let secureVideoOutputPortField = UITextField()
    private let httpsMode = ChoiceMenu(items: [CWL("本地 IP"), "sslip.io", "DuckDNS"])
    private let httpsDomainField = UITextField()
    private let httpsTokenField = UITextField()
    private let httpsStatus = StatusLabel()
    private let portStatus = StatusLabel()
    private let pictureInPictureButton = UIButton(type: .system)
    private var zeehoBleWake: ZeehoBleWake?
    private let handlebarVolume = HandlebarBluetoothControl()
    private let zeehoWakeStatus = UILabel()
    private let telemetryStatus = UILabel()
    private var telemetryProbe: ZeehoTelemetryProbe?
    private var gattDump: ZeehoBleGattDump?
    private let zeehoWakeAutoStart: UISwitch = {
        let toggle = UISwitch(); toggle.isOn = false; return toggle
    }()
    /// 投屏保持：每 30 秒重发一次「开始投屏」，把仪表从主页/熄屏拉回投屏页。
    private let zeehoKeepMirrorSwitch: UISwitch = {
        let toggle = UISwitch(); toggle.isOn = true; return toggle
    }()
    private let autoReconnectSwitch = UISwitch()
    private let requirementSwitch = UISwitch()
    private let autoStartOnLaunchSwitch = UISwitch()
    private let bluetoothWakeSwitch = UISwitch()
    private var currentWiFiName: String?
    /// SSID 看起来是仪表网络（ZEEHO-xxxx 或已选预设）：即使暂时没 IPv4，也不该显示“未连接”。
    private var wifiSSIDLooksInstrument: Bool {
        let candidates = [currentWiFiName, WiFiPresetStore.selected()?.ssid]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for ssid in candidates {
            if ssid.uppercased().hasPrefix("ZEEHO") { return true }
            if let selected = WiFiPresetStore.selected()?.ssid,
               selected.caseInsensitiveCompare(ssid) == .orderedSame { return true }
        }
        return false
    }
    private var instrumentWiFiProbeOK = false
    private var instrumentWiFiProbeSettled = false
    private var lastProbeOK: Bool?
    private var castPreflightProbeRunning = false
    private var castPreflightProbeTries = 0
    private var probingInstrumentWiFi = false
    private var lastInstrumentWiFiProbeAt = -Double.infinity
    private let driveControl = ChoiceMenu(items: [CWL("左舵"), CWL("右舵")])
    private let networkSummary = UILabel()
    private let locationManager = CLLocationManager()
    private var awaitingNetworkPermission = false
    private var activeWiFiForm: UUID?
    private var fetchingNetwork = false
    private var canDetectWiFiName: Bool { (Bundle.main.object(forInfoDictionaryKey: "TDSWiFiNameDetection") as? String) == "YES" }
    /// The settings sheet while it is shown.
    private weak var settingsNavigation: UINavigationController?
    private let transportProbeButton = UIButton(type: .system)
    private let orientationControl = ChoiceMenu(items: [CWL("横屏"), CWL("竖屏")])
    private let wifiPathMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private var networkStartupTask: Task<Void, Never>?
    private var networkAttempt: WiFiStartup? {
        willSet { networkAttempt?.cancel() }
    }
    private var browserWiFiStability = WiFiStartupStability()
    private var lastWiFiPath: Network.NWPath?
    private var waitingForNetwork = false
    private var networkRestartCount = 0
    private var localStartupID: UUID?
    private let aspectRatioControl = ChoiceMenu(items: [CWL("预设比例")] + ReceiverConfiguration.aspectRatios.map(\.title))
    private let resolutionControl = ChoiceMenu(items: ReceiverConfiguration.resolutions.map { "\($0.label)（\($0.width)×\($0.height)）" })
    private let frameRateControl = ChoiceMenu(items: [CWL("自动"), "30 FPS", "60 FPS"])
    private let codecControl = ChoiceMenu(items: [CWL("自动"), "H.264", "H.265"])
    /// 0 = follow the head unit's screen, 1 = the fixed resolution.
    private let sizeModeControl = ChoiceMenu(items: [CWL("跟随车机"), CWL("固定尺寸")])
    private let iconSizeControl = ChoiceMenu(items: ReceiverConfiguration.iconSizes.map { "\($0.title)（\($0.widthMM) mm）" })
    private let autoRestartSwitch = UISwitch()
    private let performanceControl = ChoiceMenu(items: BrowserPerformance.allCases.map(\.title))
    private let showTouchesSwitch = UISwitch()
    private let carButtonSwitch = UISwitch()
    private static let customVehicleIconKey = "customVehicleButtonPNG"
    private var customVehicleIcon: Data? { UserDefaults.standard.data(forKey: Self.customVehicleIconKey) }
    private var importingVehicleIcon = false
    /// 0 = off, 1 = when leaving the app, 2 = as soon as CarPlay shows.
    private let pictureInPictureTiming = ChoiceMenu(items: [CWL("关闭"), CWL("离开 App 时"), CWL("出画面后立即")])
    private var didRequestImmediatePiP = false
    /// What the running session was started with; compared against what the head unit reports.
    private var liveDisplay: DisplayPlan?
    /// Screen reported by a browser in this run; it wins over the saved default.
    private var reportedScreen: CarScreen?
    private var primaryViewer: UUID?
    private var screenAdaptation: DispatchWorkItem?
    /// Automatic restarts for lighter settings in this connection; at most two.
    private var autoRestarts = 0
    /// 1.6.24：浏览器监听器失效后的重试时刻；60 秒窗口内最多 2 次。
    private var listenerRetries: [TimeInterval] = []
    /// 1.6.25：快速切网后的 8 秒一键加入兜底；token 防止旧任务影响新手动启动。
    private var fastHandoffFallbackTask: DispatchWorkItem?
    private var fastHandoffToken: UUID?
    /// 0 = normal, 1 = 30 FPS, 2 = also at most 720p. Raised by CWL("自动重启") when a browser keeps hitching.
    private var lightLevel = 0
    private var restartingAutomatically = false
    /// 自动重连：链路丢失后进入等待（不轮询，等 BLE/Wi-Fi/前台事件）。
    private var autoReconnectWaiting = false
    private var autoReconnectAttempt = 0
    private var autoReconnectRetry: DispatchWorkItem?
    private var autoReconnectSettleTask: DispatchWorkItem?
    private var autoReconnectExhaustedLogged = false
    private var autoReconnectLastAttemptAt: TimeInterval = 0
    private var autoReconnectNetworkMisses = 0
    private var blackRestartAt: TimeInterval = 0
    private var carPlayMissingShown = false
    private var autoReconnectStarting = false
    /// 自动停止（蓝牙断开）触发的 stop，不清等待状态。
    private var autoStoppingForLinkLoss = false
    private var hasCastedThisRun = false
    private var didFirstAutoStart = false
    private var pendingRestartReason: String?
    private let appearanceControl = ChoiceMenu(items: ReceiverConfiguration.Appearance.allCases.map(\.title))
    private let secureBrowserURLLabel = UILabel()
    private let secureBrowserCopyButton = UIButton(type: .system)
    private let secureBrowserRow = UIStackView()
    private let secureBrowserDisclosure = UIButton(type: .system)
    private let httpsExpandedKey = "browserHTTPSExpanded"
    private var httpsExpanded: Bool { UserDefaults.standard.bool(forKey: httpsExpandedKey) }
    private let browserCard = UIStackView()
    private let zeehoCard = UIStackView()
    private let zeehoCardStatus = UILabel()
    /// 极核卡片里的实时状态：帧率 / 码率 / 编码档位。
    /// 车型选择：原生下拉菜单（品牌 → 车型）。
    private lazy var modelMenuButton: UIButton = {
        let button = UIButton(type: .system)
        var config = UIButton.Configuration.tinted()
        config.image = UIImage(systemName: "chevron.down")
        config.imagePlacement = .trailing
        config.imagePadding = 4
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
        config.cornerStyle = .capsule
        config.titleLineBreakMode = .byTruncatingTail
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.preferredFont(forTextStyle: .caption1)
            return outgoing
        }
        button.configuration = config
        button.showsMenuAsPrimaryAction = true
        button.titleLabel?.numberOfLines = 1
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return button
    }()
    let zeehoStatsLabel = UILabel()
    /// 本次会话实际使用的目标帧率（设置可能已被改过，统计要用会话值）。
    private var activeZeehoFrameRate: ZeehoFrameRate = .fps25
    /// 极核卡片标题（随车型变化：品牌+型号+仪表连接）。
    var zeehoCardTitleLabel: UILabel?
    /// 实验开关：媒体协商改为 JPEG。
    /// 媒体格式二选一：H.264（默认）/ JPEG（部分旧屏）。挪到「连接设置」页。
    private let zeehoFormatControl = ChoiceMenu(items: [CWL("H.264（默认）"), CWL("JPEG（部分旧屏）")])
    /// 车型与仪表分辨率不符时的“一键切换”按钮。
    private var zeehoFixButton: UIButton?
    /// 外部输出（极核/春风/九号/台铃）必须先连上仪表，App 内才显示预览。
    var awaitingOutputConnection = false
    var outputConnected = false
    /// 仪表断开后的自动重连计数（每次成功投屏清零，最多连续 5 次）。
    var autoReconnectAttempts = 0
    var autoReconnectScheduled = false
    /// 首次断连时间：重连窗口从这里起算（与春风一致，最多撑 3 分钟）。
    var autoReconnectSince: Date?
    /// 测试投屏：下一次启动时用测试画面代替 CarPlay 画面。
    var testPatternMode = false
    private var diagnosticSuppressAutoStart = false
    private var pendingTestPatternOverride: Bool?
    private var ae8FallbackActive = false
    private var didAutoSkip10930 = false
    /// 当前这次投屏就是「测试投屏」（用来决定要不要保存检测到的尺寸/车型）。
    var testingCasting = false
    // MARK: 测试投屏 · 先识别锁定，再做稳定性轮测
    enum ZeehoTestPhase: Equatable { case idle, identifying, rounds }
    /// 本次测试从「开始测试」到汇总弹窗之间为 true。
    var zeehoTestRunning = false
    var zeehoTestPhase: ZeehoTestPhase = .idle
    /// 当前正在尝试的组合下标；nil 表示组间空档或结束。
    var zeehoTestGroupIndex: Int?
    /// 稳定性轮数 / 当前轮次。
    static let zeehoTestRounds = 3
    var zeehoTestRound = 0
    /// 每个组合的 3 次尝试结果。
    var zeehoTestResults: [ZeehoComboTestResult] = []
    /// 识别阶段锁定的尺寸/车型；锁定后所有轮测和应用都用它。
    var zeehoTestLockedSize: InstrumentFrameSize?
    var zeehoTestLockedHUName: String?
    var zeehoTestLockedModel: String?
    var zeehoTestLockedNativeNewStack = false
    /// 本次识别尝试拿到的原始数据。
    var zeehoTestCurrentHUName: String?
    var zeehoTestCurrentSize: InstrumentFrameSize?
    var zeehoTestAttemptStartedAt: Date?
    var zeehoTestConnected = false
    var zeehoTestFirstFrameAt: Date?
    var zeehoTestFrameCount = 0
    var zeehoTestMeasurementStartedAt: Date?
    var zeehoTestMeasuredFPS: Double?
    var zeehoTestReportedSizeText: String?
    var zeehoTestMismatch = false
    var zeehoTestConsecutiveNoSession = 0
    var zeehoTestGroupTimeout: DispatchWorkItem?
    var zeehoTestMeasureTimeout: DispatchWorkItem?
    var zeehoTestSettleWorkItem: DispatchWorkItem?
    var zeehoTestGlobalTimeout: DispatchWorkItem?
    var zeehoTestStepToken = UUID()
    // MARK: 车机黑底诊断页（1.5.44）
    /// 诊断会话：CarPlay 实况 3 秒后切到黑底诊断页，结束再切回 CarPlay。
    var diagnosticSessionActive = false
    /// 当前诊断页快照：会话重启（组合检测）时用它继续显示同一页。
    var diagnosticPageSnapshot: ZeehoDiagnosticPage?
    var diagnosticComboPageProvider: (() -> ZeehoDiagnosticPage?)?
    /// 车机当前是否真的显示着诊断页（来自 ZeehoOutput 的首帧回调，主线程）。
    var diagnosticInstrumentShowingPage: Bool?
    var onDiagnosticInstrumentState: ((Bool) -> Void)?
    /// 组合检测并入诊断：由诊断面板触发，引擎内部继续用 zeehoTest* 状态。
    var diagnosticComboRunning = false
    var onDiagnosticComboProgress: ((String) -> Void)?
    var onDiagnosticComboFinished: (([ZeehoComboTestResult], ZeehoTestRecommendation?) -> Void)?
    var onDiagnosticComboFailed: ((String) -> Void)?
    /// 1.5.45 的 24 步链采样点（主线程写入，诊断面板读取）。
    var diagnosticRunStartAt: Date?
    var diagnosticCarPlayFirstAt: Date?
    var diagnosticStreamingAt: Date?
    var diagnosticBlackFrames = 0
    /// 1.6.7：已发往仪表的视频帧计数（关键帧 ACK 耗时用）。
    var diagnosticFrameCount = 0
    var diagnosticFirstFrameSentAt: Date?
    var diagnosticCodecErrorSeen = false
    /// 1.6.1：诊断第 22 步降档——降档前的尺寸（诊断结束还原用）。
    private var diagnosticSourceBeforeDowngrade: InstrumentFrameSize?
    /// 1.6.1：降档重连的时刻，用来做首帧时间戳守卫，避免把旧画面当成降档成功。
    private(set) var diagnosticDowngradeAt: Date?
    /// 1.6.2：故障诊断阶段 B 的探测开关——只影响本次会话，结束必须清掉（不动用户设置）。
    var diagnosticProbeFrameRate: ZeehoFrameRate?
    var diagnosticProbeJPEG = false
    private(set) var diagnosticProbeSize: InstrumentFrameSize?
    /// 1.5.72：协议回执标记（0x10020 会话能力 / 0x103a0 配置通知），诊断步真判定用。
    var diagnosticCapabilitySeen = false
    var diagnosticConfigSeen = false
    /// 1.5.79：诊断上传包名标签（稳定性检测 / 故障诊断），供故障诊断自动上传改名。
    var diagnosticUploadLabel = CWL("稳定性检测")
    /// 1.5.87：故障排查内部临时切旧协议（不对用户暴露开关）。
    var diagnosticForceLegacyStack = false
    var diagnosticCodecErrorCount = 0
    var diagnosticStatsLines: [String] = []
    var diagnosticLastReport: String?
    var diagnosticLastUploadAt: Date?
    /// 201：诊断断点——这次 CarPlay 走到哪一步（0 没连上 / 1 控制连接 / 2 配对通过 / 3 开始播放）。
    private var diagnosticCarPlayStageValue = 0
    /// 1.6.11：诊断只读标记——本次 CarPlay 是否真的收到了视频画面请求（类型 110）。
    private var diagnosticCarPlayVideoRequestedValue = false
    /// 测试投屏 / 全系自适应要尝试的组合数（3 组：新协议 H.264、新协议 JPEG、旧协议 H.264）。
    static var zeehoComboCount: Int { ZeehoAdaptiveCombo.allCases.count }
    /// 本次会话是否已经因为“分辨率不匹配”自动换过车型（只换一次，避免来回跳）。
    var mismatchFixAttempted = false
    /// 本次会话是否已自动尝试过 JPEG 回退（只试一次）。
    var didTryJPEGFallback = false
    /// 下一次启动是否用 JPEG 协商（只作用于本次会话，不写用户设置）。
    var castJPEGFallbackPending = false
    /// 一次点击内的自动重连：已经用掉的重连次数（0 = 第一次连接）。
    /// 仪表不回 10711 时，同一次点击里连续重连，比让用户手动点准得多。
    var castAutoRetryAttempts = 0
    static let castAutoRetryLimit = 3
    var castAutoRetryTask: DispatchWorkItem?
    /// 正在只重连 PXC 时的短提示（首页状态与按钮用）。
    var castRetryText: String?
    /// 本次启动的重连结果，写进一键诊断头部。
    var castAttemptSummary: String?
    /// “协商通过但迟迟没有首帧”的看门狗（AE3 Pro / AE6 U 这类）。
    var negotiationWatchdog: DispatchWorkItem?
    /// 极核「全系自适应」：当前正在尝试的组合下标（0..<ZeehoAdaptiveCombo.allCases.count）。
    var zeehoAdaptiveAttemptIndex = 0
    /// 防止失败通知与看门狗同时推进组合，导致跳过某一组。
    var zeehoAdaptiveAdvancing = false
    static let zeehoAdaptiveBestComboKey = "zeehoAdaptiveBestCombo"
    /// 自适应档（全系/一代/二代）自动匹配的源画布尺寸；nil = 用 profile 默认。
    var zeehoAdaptiveSourceSize: InstrumentFrameSize?
    /// 1.6.1：诊断降档期间的强制尺寸——非 nil 时禁止「自动匹配 / 记忆尺寸」覆盖它；
    /// 诊断结束必须清掉（诊断只取数，不改用户设置）。
    private var zeehoForcedSourceSize: InstrumentFrameSize?
    /// 本次会话是否已自动匹配过源画布（防反复重启）。
    var zeehoAdaptiveAutoMatched = false
    /// 诊断：每 30 秒记录一次内存，定位 jetsam（用一会就被系统杀）。
    var memoryLogTimer: Timer?
    /// 1.6.19：仅 AE6 Pro 持续高内存时自动清理可重建画面缓存。
    private var ae6MemoryTimer: Timer?
    private var ae6Pressure = AE6CachePressure()
    var waitsForExternalOutput: Bool {
        outputMode != .browser && outputMode != .carLife && outputMode != .airPlay
    }
    /// 从日志里识别出的仪表信息（HUName / 上报分辨率）。
    var meterName: String?
    var meterSizeText: String?
    var meterIsTestFixture = false
    private var currentZeehoFPS: Double?
    private var currentZeehoBitrateBps: Int?
    private let zeehoStatus = StatusLabel()
    private let zeehoAddressField = UITextField()
    private let zeehoSEPlusAddressField = UITextField()
    private let zeehoSEPlusAutomaticSwitch = UISwitch()
    private let zeeho62AutomaticSwitch = UISwitch()
    private let zeehoSEPlusFrameRateControl = ChoiceMenu(items: ZeehoFrameRate.allCases.map(\.title))
    private let zeehoSEPlusCanvasControl = ChoiceMenu(items: ZeehoCanvas.allCases.map(\.title))
    private let zeehoSEPlusVideoModeControl = ChoiceMenu(items: ZeehoVideoMode.allCases.map(\.title))
    /// AE4i Pro+ 单独可调：帧率、码率、H.264 档位。
    private let zeehoAE4iFrameRateControl = ChoiceMenu(items: ZeehoFrameRate.allCases.map(\.title))
    private let zeehoAE4iBitrateControl = ChoiceMenu(items: ZeehoBitrate.allCases.map(\.title))
    private let zeehoAE4iEncodeProfileControl = ChoiceMenu(items: ZeehoEncodeProfile.allCases.map(\.title))
    /// 春风、极核 SE+：只加码率与编码档位（帧率仍由仪表协议决定）。
    private let cfmotoBitrateControl = ChoiceMenu(items: ZeehoBitrate.allCases.map(\.title))
    private let cfmotoEncodeProfileControl = ChoiceMenu(items: ZeehoEncodeProfile.allCases.map(\.title))
    private let zeehoSEPlusBitrateControl = ChoiceMenu(items: ZeehoBitrate.allCases.map(\.title))
    private let zeehoSEPlusEncodeProfileControl = ChoiceMenu(items: ZeehoEncodeProfile.allCases.map(\.title))
    private let audioRoutePicker: AVRoutePickerView = {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.widthAnchor.constraint(equalToConstant: 44).isActive = true
        picker.heightAnchor.constraint(equalToConstant: 36).isActive = true
        return picker
    }()
    private var selectedZeehoCanvas: ZeehoCanvas {
        ZeehoCanvas(rawValue: zeehoSEPlusCanvasControl.selectedSegmentIndex) ?? .wide
    }
    private var selectedZeehoVideoMode: ZeehoVideoMode {
        guard outputMode == .zeehoSEPlus else { return .transcode }
        let mode = ZeehoVideoMode(rawValue: zeehoSEPlusVideoModeControl.selectedSegmentIndex) ?? .transcode
        return mode.effective(for: selectedZeehoFrameRate)
    }
    private var audioRouteDescription: String {
        AVAudioSession.sharedInstance().currentRoute.outputs.map { "\($0.portName)（\($0.portType.rawValue)）" }.joined(separator: "、")
    }
    private var selectedZeehoFrameRate: ZeehoFrameRate {
        if outputMode == .zeehoAE4i || outputMode == .zeehoAE4Max25 || outputMode == .zeehoAdaptive || outputMode == .zeehoAE5iPro || outputMode == .zeehoAE4Pro || outputMode == .zeehoAE8 || outputMode == .zeehoAE6 { return selectedZeehoAE4iFrameRate }
        guard outputMode == .zeehoSEPlus else { return .fps25 }
        let rates = ZeehoFrameRate.allCases
        let index = max(0, min(zeehoSEPlusFrameRateControl.selectedSegmentIndex, rates.count - 1))
        return rates[index]
    }
    private var selectedZeehoAE4iFrameRate: ZeehoFrameRate {
        let rates = ZeehoFrameRate.allCases
        let index = max(0, min(zeehoAE4iFrameRateControl.selectedSegmentIndex, rates.count - 1))
        return rates[index]
    }
    private var selectedZeehoAE4iBitrate: ZeehoBitrate {
        let options = ZeehoBitrate.allCases
        let index = max(0, min(zeehoAE4iBitrateControl.selectedSegmentIndex, options.count - 1))
        return options[index]
    }
    private var selectedZeehoAE4iEncodeProfile: ZeehoEncodeProfile {
        let options = ZeehoEncodeProfile.allCases
        let index = max(0, min(zeehoAE4iEncodeProfileControl.selectedSegmentIndex, options.count - 1))
        return options[index]
    }
    private var selectedCfmotoBitrate: ZeehoBitrate {
        let options = ZeehoBitrate.allCases
        let index = max(0, min(cfmotoBitrateControl.selectedSegmentIndex, options.count - 1))
        return options[index]
    }
    private var selectedCfmotoEncodeProfile: ZeehoEncodeProfile {
        let options = ZeehoEncodeProfile.allCases
        let index = max(0, min(cfmotoEncodeProfileControl.selectedSegmentIndex, options.count - 1))
        return options[index]
    }
    private var selectedZeehoSEPlusBitrate: ZeehoBitrate {
        let options = ZeehoBitrate.allCases
        let index = max(0, min(zeehoSEPlusBitrateControl.selectedSegmentIndex, options.count - 1))
        return options[index]
    }
    private var selectedZeehoSEPlusEncodeProfile: ZeehoEncodeProfile {
        let options = ZeehoEncodeProfile.allCases
        let index = max(0, min(zeehoSEPlusEncodeProfileControl.selectedSegmentIndex, options.count - 1))
        return options[index]
    }
    private var usesAutomaticZeehoAddress: Bool {
        if outputMode == .zeehoSEPlus { return zeehoSEPlusAutomaticSwitch.isOn }
        return (outputMode == .zeeho || outputMode == .zeehoAE4i || outputMode == .zeehoAE4Max25 || outputMode == .zeehoAdaptive || outputMode == .zeehoAE5iPro || outputMode == .zeehoAE4Pro || outputMode == .zeehoAE8 || outputMode == .zeehoAE6) && zeeho62AutomaticSwitch.isOn
    }
    private var activeZeehoAddressField: UITextField {
        outputMode == .zeehoSEPlus ? zeehoSEPlusAddressField : zeehoAddressField
    }
    private func updateZeehoStatus(_ message: String) {
        if diagnosticComboRunning { onDiagnosticComboProgress?(message) }
        if message.contains(CWL("正在投屏")) { diagnosticStreamingAt = Date() }
        if testingCasting, zeehoTestRunning, zeehoTestGroupIndex != nil {
            noteZeehoTestState(message)
        }
        // PXC-only 重连 / 等待仪表恢复：首页状态显示「正在重连…」或「仪表暂时离线…」。
        if message.contains(CWL("正在重连极核仪表")) || message.contains(CWL("仪表暂时离线")) {
            castRetryText = message.replacingOccurrences(of: CWL("极核仪表"), with: "")
            if !testingCasting, !zeehoTestRunning { statusLabel.text = message }
        } else if message.contains(CWL("正在投屏")) || message.contains(CWL("仪表已连接")) || message.contains(CWL("连接失败")) {
            castRetryText = nil
        }
        let streaming = message.contains(CWL("正在投屏"))
        if streaming {
            markOutputConnected()
            clearZeehoDiagnostic()
        } else if zeehoStatsLabel.text?.hasPrefix(CWL("诊断：")) != true {
            zeehoStatsLabel.isHidden = true
        }
        if !testingCasting, !zeehoTestRunning {
            let failed = message.contains(CWL("连接失败"))
                || message.contains(CWL("超时"))
                || message.contains(CWL("没有响应"))
                || message.contains(CWL("未就绪"))
                || message.contains(CWL("会话已关闭"))
            if failed {
                switch castPhase {
                case .connecting, .streaming:
                    markCastFailed(CWL("仪表连接失败：") + message)
                case .idle, .failed:
                    break
                }
            }
        }
        zeehoStatus.text = message
        zeehoCardStatus.text = message
    }
    private let motorcycleCard = UIStackView()
    private let motorcycleCardStatus = UILabel()
    private let motorcycleStatus = StatusLabel()
    private let motorcycleAddressField = UITextField()
    private let eryaVideoPortField = UITextField()
    private let eryaControlPortField = UITextField()
    private var motorcycleLoadedAddressKey: String?
    private var motorcycleScanner: ThinkerRideBLE?
    private var motorcycleScanGeneration = 0
    private var motorcycleBluetoothKey: String { "motorcycleBLE-" + (outputMode.motorcycleProfile?.rawValue ?? "") }
    private var motorcycleAddressKey: String { "motorcycleIP-" + (outputMode.motorcycleProfile?.rawValue ?? "") }
    private func updateMotorcycleStatus(_ message: String) { motorcycleStatus.text = message; motorcycleCardStatus.text = message }

    private let cfmotoCard = UIStackView()
    private let cfmotoCardStatus = UILabel()
    private let cfmotoStatus = StatusLabel()
    private let cfmotoAddressField = UITextField()
    private let zeehoExpAckMediaSwitch = UISwitch()
    private let zeehoExpSingleStartSwitch = UISwitch()
    private let zeehoExpAE8CanvasSwitch = UISwitch()
    private let ae8FallbackSwitch = UISwitch()
    /// 1.6.7 实验（默认关）：诊断重连时换车辆身份，验证 iPhone 是否按旧身份缓存 CarPlay 会话。
    private let diagnosticFreshIdentitySwitch = UISwitch()
    private let zeehoExpPhoneScreenSwitch = UISwitch()
    private let zeehoExpNoExSwitch = UISwitch()
    private let followReportedSizeSwitch = UISwitch()
    private let zeehoAE5iCompactSwitch = UISwitch()
    private let localCarPlayIOS16UptimeSwitch = UISwitch()
    private let localCarPlayIOS16OpeningSwitch = UISwitch()
    private var pendingAutoStartReason: String?
    private var performingAutoStart = false
    private var autoWakeStartPending = false
    private var autoStartBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    /// 春风 5 寸 / 6.2 寸共用地址与端口，只有画面规格不同。
    private var cfmotoProfile: CfmotoProfile? {
        switch outputMode {
        case .cfmoto5: return .fiveInch
        case .cfmoto62: return .sixInch
        default: return nil
        }
    }
    private func updateCfmotoStatus(_ message: String) {
        cfmotoStatus.text = message
        cfmotoCardStatus.text = message
    }
    private let ninebotCard = UIStackView()
    private var ninebotCardInstructions: UILabel?
    private var ninebotInstructions: String {
        return outputMode == .ninebot
            ? CWL("连接仪表 Wi-Fi，先启动本机 CarPlay。没有画面时，再到九号出行开启投屏导航。")
            : CWL("加入仪表 Wi-Fi 后，先在这里启动 CarPlay，再到九号出行开启投屏导航，并让九号出行留在后台。")
    }
    private let ninebotCardStatus = UILabel()
    private let ninebotStatus = StatusLabel()
    private let ninebotAddressField = UITextField()
    private let ninebot43AddressField = UITextField()
    private var activeNinebotAddressField: UITextField { outputMode == .ninebot43 ? ninebot43AddressField : ninebotAddressField }
    private func updateNinebotStatus(_ message: String) {
        ninebotStatus.text = message
        ninebotCardStatus.text = message
    }
    private let tailingCard = UIStackView()
    private let tailingCardStatus = UILabel()
    private let tailingAddressField = UITextField()
    private let tailingStatus = StatusLabel()
    private func updateTailingStatus(_ message: String) {
        tailingStatus.text = message; tailingCardStatus.text = message
    }
    private let carLifeCard = UIStackView()
    private let airPlayCard = UIStackView()
    private let carLifeCardStatus = UILabel()
    private let airPlayCardStatus = UILabel()
    private let airPlayRoutePicker = AVRoutePickerView()
    private let airPlayRetryButton = UIButton(type: .system)
    private let browserURLLabel = UILabel()
    private let browserViewersLabel = UILabel()
    private let browserCopyButton = UIButton(type: .system)
    private let bluetoothSetupSwitch = UISwitch()
    private var needsNetworkDetails: Bool { modeControl.selectedSegmentIndex != 0 || bluetoothSetupSwitch.isOn }
    private let startButton = UIButton(type: .system)
    private let heading = UILabel()
    private let explanation = UILabel()
    private let creditLabel = UILabel()
    private let statusLabel = UILabel()
    private let startupHint = UILabel()
    private let overviewCard = UIStackView()
    private let overviewVehicleValue = UILabel()
    private let overviewQualityValue = UILabel()
    private let overviewWiFiValue = UILabel()
    private let overviewBluetoothValue = UILabel()
    private let overviewAutoStartButton = UIButton(type: .system)
    private let overviewAutoWakeButton = UIButton(type: .system)
    private let overviewBluetoothWakeButton = UIButton(type: .system)
    private var overviewTimer: Timer?
    private var heroStack: UIStackView!
    private let homeHeaderRow = UIStackView()
    private let homeTitleLabel = UILabel()
    private let homeStatusLabel = UILabel()
    private let homeActionRow = UIStackView()
    private let homeStartRow = UIStackView()
    private let homeStartButton = UIButton(type: .system)
    private let homeTestButton = UIButton(type: .system)
    private let overviewContainer = UIView()
    private let overviewWiFiKeyLabel = UILabel()
    private let overviewBluetoothKeyLabel = UILabel()
    private let homePreviewPlaceholder = UILabel()
    private let vehicleSwitchButton = UIButton(type: .system)
    private let homeAboutButton = UIButton(type: .system)
    private let homeSettingsButton = UIButton(type: .system)
    private let homeUsageCard = UIStackView()
    private let homeScroll = UIScrollView()
    private let bugReportButton = UIButton(type: .system)
    private let homePreviewCaption = UILabel()
    private let testPatternPreview = UIImageView()
    private let testPatternCanvas = TestPatternCanvas()
    private lazy var testPatternContext = CIContext(options: nil)
    private var testPatternTimer: Timer?
    private var settingsBarButton: UIBarButtonItem?
    private static let zeehoDisplayModelKey = "zeehoDisplayModelName"
    private enum ZeehoStartMode: String { case auto, adaptive, model }
    private static let zeehoStartModeKey = "zeehoStartMode"
    private var zeehoStartMode: ZeehoStartMode {
        get { ZeehoStartMode(rawValue: UserDefaults.standard.string(forKey: Self.zeehoStartModeKey) ?? "") ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: Self.zeehoStartModeKey) }
    }
    private var zeehoDisplayModel: String? {
        get { UserDefaults.standard.string(forKey: Self.zeehoDisplayModelKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.zeehoDisplayModelKey) }
    }

    /// 投屏生命周期状态机：日志里输出 [STATE] 跳转，后续逐步替换零散布尔标志。
    private let castFlow = CastFlowState()
    private var castStartIPv4: String?
    private var didOfferLaunchAnnouncement = false

    private func noteCastFlow(_ transition: CastTransition?) {
        guard let transition else { return }
        StructuredEventLog.shared.record("state.transition",
                                         ["from": transition.from.rawValue,
                                          "to": transition.to.rawValue,
                                          "reason": transition.reason])
        log("[STATE] \(transition.from.rawValue) → \(transition.to.rawValue)：\(transition.reason)")
    }

    /// 年份款分辨率表：同名不同年款，分辨率不同（AE8 MY24=800×400、MY25=1280×675）。
    /// 默认「跟随仪表上报」，这里只存各款的兜底默认值。
    private static let zeehoYearVariantSizes: [String: (Int, Int)] = [
        "AE8 S+ MY24": (800, 400),
        "AE8 S+ MY25": (1280, 675),
        "AE4i Pro+": (2048, 968),
        "AE4i Pro": (2048, 968),
        "AE4i": (2048, 968),
        "AE4 MAX2": (1024, 600),
        "AE4 MAX": (1024, 600),
        "AE4 MY25": (1024, 600),
        "AE4 SE+": (1600, 770),
        "AE4 Pro": (1024, 488),
        "AE4 SE": (1024, 600),
        "AE5i": (1024, 600),
        "AE5i Pro": (1024, 600),
        "AE3": (1600, 770),
        "AE3 Pro": (1600, 770),
        "AE6 Pro": (2048, 968),
        "AE6": (1024, 484),
        "AE2 Pro": (1024, 480),
        "AE2": (1024, 480),
    ]

    static func yearVariantSize(forModel name: String) -> InstrumentFrameSize? {
        // 长款名优先（AE8 S+ MY24 比 AE8 长），避免被系列名先命中。
        for variant in zeehoYearVariantSizes.keys.sorted(by: { $0.count > $1.count }) where name.contains(variant) {
            let size = zeehoYearVariantSizes[variant]!
            return InstrumentFrameSize(width: size.0, height: size.1)
        }
        return nil
    }

    private static func fixedSize(forModel name: String) -> InstrumentFrameSize? {
        if name.contains("AE6 Pro") { return InstrumentFrameSize(width: 2048, height: 968) }
        if name.contains("AE8"), UserDefaults.standard.bool(forKey: "zeehoExpAE8Canvas720") {
            return InstrumentFrameSize(width: 1280, height: 720)
        }
        return yearVariantSize(forModel: name)
    }

    /// 已知 HUName 的仪表尺寸：下次启动前直接用，避免先按默认尺寸谈崩再重试。
    private static func size(forHUName name: String) -> InstrumentFrameSize? {
        if name.hasPrefix("ZEEHO-220500") { return InstrumentFrameSize(width: 1280, height: 676) }
        if name.hasPrefix("ZEEHO-1953e4") { return InstrumentFrameSize(width: 1024, height: 488) }
        if name.hasPrefix("ZEEHO-d53115") { return InstrumentFrameSize(width: 1024, height: 488) }
        return nil
    }

    private static let zeehoReportedSizesKey = "zeehoReportedSizesByHUName"

    static func rememberReportedSize(_ text: String, huName: String?) {
        guard let huName, !huName.isEmpty else { return }
        var map = UserDefaults.standard.dictionary(forKey: zeehoReportedSizesKey) as? [String: String] ?? [:]
        guard map[huName] != text else { return }
        map[huName] = text
        UserDefaults.standard.set(map, forKey: zeehoReportedSizesKey)
    }

    static func lastReportedSize(huName: String?) -> InstrumentFrameSize? {
        guard let huName,
              let map = UserDefaults.standard.dictionary(forKey: zeehoReportedSizesKey) as? [String: String],
              let text = map[huName] else { return nil }
        return parseFrameSize(text)
    }

    static func isPlausibleReportedSize(_ size: InstrumentFrameSize) -> Bool {
        guard size.width >= 480, size.width <= 2048,
              size.height >= 272, size.height <= 1080,
              size.width % 2 == 0, size.height % 2 == 0 else { return false }
        let aspect = Double(size.width) / Double(size.height)
        return aspect >= 1.2 && aspect <= 3.6
    }

    private static let zeehoAE5iCompactSourceKey = "zeehoAE5iCompactSource"
    private static let localCarPlayIOS16UptimeKey = "localCarPlayIOS16UptimeClock"
    private static let localCarPlayIOS16OpeningKey = "localCarPlayIOS16OpeningRecovery"
    private var zeehoAE5iCompactSourceEnabled: Bool {
        UserDefaults.standard.bool(forKey: Self.zeehoAE5iCompactSourceKey)
    }
    private var isZeehoAE5iModel: Bool {
        outputMode == .zeehoAE5iPro
            || zeehoDisplayModel?.contains("AE5i") == true
            || recognizedZeehoModel?.contains("AE5i") == true
    }
    private var isZeehoAE3Model: Bool {
        zeehoDisplayModel?.contains("AE3") == true
            || recognizedZeehoModel?.contains("AE3") == true
    }
    private var isAE6ProMemoryWatch: Bool {
        outputMode == .zeehoAE6
            || zeehoDisplayModel?.contains("AE6 Pro") == true
            || recognizedZeehoModel?.contains("AE6 Pro") == true
    }

    private var effectiveZeehoPreset: InstrumentFrameSize? {
        // 1.6.10 实验（默认关）：AE5i/AE5i Pro 的 CarPlay 源画布避开上下系统栏。
        // 开关关闭时继续走原有行为（跟随上报/固定 1024×600）。
        if isZeehoAE5iModel, zeehoAE5iCompactSourceEnabled {
            return InstrumentFrameSize(width: 1024, height: 484)
        }
        if zeehoStartMode == .model,
           (UserDefaults.standard.object(forKey: "zeehoFollowReportedSize") as? Bool ?? true),
           let model = zeehoDisplayModel,
           ["AE5i", "AE4", "AE8"].contains(where: { model.contains($0) }),
           let reported = Self.lastReportedSize(huName: UserDefaults.standard.string(forKey: "zeehoLastMeterHUName")),
           Self.isPlausibleReportedSize(reported) {
            return reported
        }
        if let name = zeehoDisplayModel, let size = Self.fixedSize(forModel: name) { return size }
        if let name = recognizedZeehoModel, let size = Self.fixedSize(forModel: name) { return size }
        if let raw = UserDefaults.standard.string(forKey: "zeehoLastMeterHUName"),
           let size = Self.size(forHUName: raw) { return size }
        if zeehoStartMode == .adaptive { return nil }
        return nil
    }

    /// AE8 面板 1280×675 是奇数；CarPlay/H.264 源画布补到 676。
    private var zeehoSourcePreset: InstrumentFrameSize? {
        guard let preset = effectiveZeehoPreset else { return nil }
        if preset.width == 1280, preset.height == 675 {
            return zeehoAE8Use720
                ? InstrumentFrameSize(width: 1280, height: 720)
                : InstrumentFrameSize(width: 1280, height: 676)
        }
        return preset
    }

    private var zeehoAE8Use720 = false

    private func carPlaySourceSize(_ reported: InstrumentFrameSize) -> InstrumentFrameSize {
        if (zeehoDisplayModel?.contains("AE8") == true || recognizedZeehoModel?.contains("AE8") == true),
           reported.width == 1280, reported.height == 675 {
            return zeehoAE8Use720
                ? InstrumentFrameSize(width: 1280, height: 720)
                : InstrumentFrameSize(width: 1280, height: 676)
        }
        return reported
    }

    private var zeehoEffectiveProfile: TailingDisplayProfile? {
        if isZeehoAE5iModel, zeehoAE5iCompactSourceEnabled { return .zeehoAE5i }
        if isZeehoAE3Model { return .zeehoAE3 }
        if let sourcePreset = zeehoSourcePreset, sourcePreset.width == 1280,
           sourcePreset.height == 676 || sourcePreset.height == 720 {
            return .zeehoAE8
        }
        return outputMode.zeehoProfile
    }

    private var startupHintTask: DispatchWorkItem?
    private var startupHintGeneration = UUID()
    private let connectionHelp = UILabel()
    private let logView = UITextView()
    private let videoSurface = H264Surface()
    /// 1.5.83：未投屏时预览框的底图（动态图片集，日夜自动切换）。
    private let idlePreviewImageView = UIImageView()
    private let inlineVideoContainer = UIView()
    private var inlineVideoConstraints: [NSLayoutConstraint] = []
    private lazy var pictureInPicture = CarPlayPictureInPicture(surface: videoSurface)
    private let keepAlive = BackgroundKeepAlive()
    private let keepAliveSwitch = UISwitch()
    private let locationKeepAlive = LocationKeepAlive()
    private let locationKeepAliveSwitch = UISwitch()
    /// 连上仪表 Wi-Fi 后自动启动（参考 liberty322 的 AutoStartCoordinator）。
    private let autoStartSwitch = UISwitch()
    private var autoStartTimer: Timer?
    /// 用户手动停止后抑制自动启动，直到仪表 Wi-Fi 断开（避免「停了 3 秒又自己起来」）。
    private var autoStartTicks = 0
    /// 用户最后一次在使用界面的时间：自动启动只在这个时间之后 30 分钟内生效。
    private var lastActiveAt = Date()
    private let headUnitOutput = ChoiceMenu(items: HeadUnitOutput.menuOrder.map(\.title))
    private enum HeadUnitOutput: Int {
        // Persisted in headUnitOutputV2. Append new modes after existing values.
        case browser, carLife, airPlay, tailing, ninebot, zeeho, ninebotSeven, ninebot43, zeehoSEPlus, zeehoAE2, cfmoto5, cfmoto62, cfmoto700MT, cfmoto800MT, cfmoto675SRR, benelliTRK, vogeDS800X, zontes368E, zontes368G, zontes703RR, qjSRT550, kove625X, moriniXCape1200, kove450Rally, kove800X, shouqu, zeehoAE4i, koveInstrument, zeehoAE4Max25, zeehoAdaptive, zeehoAE5iPro, zeehoAE4Pro, zeehoAE8, zeehoAE6
        // 极核专版：只保留浏览器 / CarLife / AirPlay / 极核自适应。
        // 其余 enum 值保留仅用于读取旧设置，不再出现在任何入口。
        static let menuOrder: [Self] = [.browser, .carLife, .airPlay, .zeehoAdaptive]
        var menuIndex: Int { Self.menuOrder.firstIndex(of: self)! }
        var title: String {
            switch self {
            case .browser: return CWL("浏览器")
            case .carLife: return "CarLife"
            case .airPlay: return "AirPlay"
            case .ninebot43: return CWL("九号 4.3 寸")
            case .ninebot: return CWL("九号 5 寸")
            case .ninebotSeven: return CWL("九号 7 寸")
            case .tailing: return CWL("台铃 4.3 寸")
            case .zeehoAdaptive: return CWL("极核（自适应）")
            case .zeehoAE4i: return CWL("极核二代屏（自适应）")
            case .zeehoAE5iPro: return CWL("极核 AE5i Pro（2025）")
            case .zeehoAE4Pro: return CWL("极核 AE4 Pro（2025）")
            case .zeehoAE8: return CWL("极核 AE8 MY25")
            case .zeehoAE6: return CWL("极核 AE6")
            case .zeehoAE4Max25: return CWL("极核 AE4 MAX（2025）6.2 寸")
            case .zeeho: return CWL("极核一代屏（自适应）")
            case .zeehoSEPlus: return CWL("极核 SE+ 5/5.5 寸")
            case .zeehoAE2: return CWL("极核 AE2 Pro 5 寸")
            case .cfmoto5: return CWL("春风 5 寸")
            case .cfmoto62: return CWL("春风 6.2 寸")
            default: return motorcycleProfile?.menuTitle ?? ""
            }
        }
        var ninebotMode: NinebotOutput.Mode? {
            switch self {
            case .ninebot: .fiveInch
            case .ninebotSeven: .sevenInch
            case .ninebot43: .fourThreeInch
            default: nil
            }
        }
        var zeehoProfile: TailingDisplayProfile? {
            switch self {
            case .zeeho: return .zeeho62
            case .zeehoAE4i: return .zeehoAE4i
            case .zeehoAE4Max25: return .zeehoAE4Max25
            case .zeehoAE2: return .zeehoAE2
            case .zeehoSEPlus: return .zeehoSEPlus
            case .zeehoAdaptive: return .zeehoAE4i
            case .zeehoAE5iPro: return .zeehoAE5i
            case .zeehoAE4Pro: return .zeehoAE4Pro
            case .zeehoAE8: return .zeehoAE8
            case .zeehoAE6: return .zeehoAE4i
            default: return nil
            }
        }
        var motorcycleProfile: MotorcycleProfile? {
            switch self {
            case .cfmoto700MT: return .cfmoto700MT
            case .cfmoto800MT: return .cfmoto800MT
            case .cfmoto675SRR: return .cfmoto675SRR
            case .benelliTRK: return .benelliTRK
            case .vogeDS800X: return .vogeDS800X
            case .zontes368E: return .zontes368E
            case .zontes368G: return .zontes368G
            case .zontes703RR: return .zontes703RR
            case .qjSRT550: return .qjSRT550
            case .kove625X: return .kove625X
            case .moriniXCape1200: return .moriniXCape1200
            case .kove450Rally: return .kove450Rally
            case .kove800X: return .kove800X
            case .koveInstrument: return .koveInstrument
            case .shouqu: return .shouqu
            default: return nil
            }
        }
        var cfmoto: Bool { self == .cfmoto5 || self == .cfmoto62 }
        var usesInstrumentWiFi: Bool { motorcycleProfile != nil || cfmoto || self == .tailing || zeehoProfile != nil || ninebotMode != nil }
        /// 是否支持在 App 内调帧率/码率/编码档位。旧协议栈固定 25 FPS / Baseline；AE2 新协议但固定 auto/baseline。
        var supportsZeehoEncodingControls: Bool {
            switch self {
            case .zeehoAE4i, .zeehoAE4Max25, .zeehoAdaptive, .zeehoAE5iPro, .zeehoAE4Pro, .zeehoAE8, .zeehoAE6: return true
            default: return false
            }
        }
    }
    private var airPlayStreamID: UUID?
    private var airPlayStreamURL: URL?
    private var airPlayPlayer: AVPlayer?
    private var airPlayRouteObservation: NSKeyValueObservation?
    private var airPlayItemObservation: NSKeyValueObservation?
    private var airPlayHealthTimer: Timer?
    private var airPlayLastVideoAt: TimeInterval?
    private var airPlayWaitingSince: TimeInterval?
    private var airPlaySourceWasStale = false
    private var airPlayTimeObservation: NSKeyValueObservation?
    #if DEBUG
    private var airPlayDiagnostic = ""
    #endif
    private static let lastAirPlayDeviceKey = "lastAirPlayDeviceName"
    private var airPlayReady = false
    private let airPlayStatus = StatusLabel()
    private func updateAirPlayStatus(_ message: String) {
        airPlayStatus.text = message
        airPlayCardStatus.text = message
        airPlayRoutePicker.isUserInteractionEnabled = airPlayReady
        airPlayRoutePicker.alpha = airPlayReady ? 1 : 0.45
        if airPlayReady {
            airPlayRoutePicker.accessibilityTraits.remove(.notEnabled)
        } else {
            airPlayRoutePicker.accessibilityTraits.insert(.notEnabled)
        }
    }
    private var outputMode: HeadUnitOutput {
        let index = headUnitOutput.selectedSegmentIndex
        return HeadUnitOutput.menuOrder.indices.contains(index) ? HeadUnitOutput.menuOrder[index] : .browser
    }
    /// 仪表自己出画面时，本机预览只是额外负担：离开 App 后暂停解码，也不再开画中画。
    private var pausesLocalPreviewWhenInactive: Bool { outputMode == .zeehoSEPlus || outputMode == .zeehoAE4i || outputMode == .zeehoAE4Max25 || outputMode == .zeehoAdaptive || outputMode == .zeehoAE5iPro || outputMode == .zeehoAE4Pro || outputMode == .zeehoAE8 || outputMode == .zeehoAE6 }
    private let carLifeAddressField = UITextField()
    private let carLifeStatus = StatusLabel()
    private func updateCarLifeStatus(_ message: String) {
        carLifeStatus.text = message
        carLifeCardStatus.text = message
    }
    struct DisplayPlan: Equatable {
        var width: Int; var height: Int; var fps: Int; var codec: VideoCodec; var iconWidthMM: Int
    }
    /// Local frames were dropped in the background; the display needs a new keyframe on return.
    private var skippedLocalVideo = false
    /// The session survives backgrounding through PiP or the silent keep-alive audio.
    private var canRunInBackground: Bool { keepAlive.isRunning || pictureInPicture.canKeepSessionInBackground }
    private let fullscreenButton = UIButton(type: .system)
    private let videoActions = UIStackView()
    private let passwordStatus = StatusLabel()
    private var videoHeight: NSLayoutConstraint!
    private var fullscreenContainer: UIView?
    private var fullscreenConstraints: [NSLayoutConstraint] = []
    private var sessionHasVehicleButton = false
    private weak var fullscreenExitButton: UIButton?
    private var fullscreenFadeTimer: Timer?
    override var prefersStatusBarHidden: Bool { fullscreenContainer != nil }
    override var prefersHomeIndicatorAutoHidden: Bool { fullscreenContainer != nil }
    private var displayedVideo = false
    private var identity: AccessoryIdentity?
    private var running = false
    enum CastPhase { case idle, connecting, streaming, failed(String) }
    private var castPhase: CastPhase = .idle
    private var castStartedAt: Date?
    private var castTimeoutTask: DispatchWorkItem?
    private var handshakeWatchdog: DispatchWorkItem?
    private var castPreflightInFlight = false
    private var castPreflightPassed = false
    private var castPreflightStartedAt: Date?
    private var castPreflightTimer: Timer?
    private var checkingForUpdates = false
    private var updateCheckTask: Task<Void, Never>?
    private var updateCheckWatchdog: DispatchWorkItem?
    private var updateTimer: Timer?
    private weak var updateSheet: UIViewController?
    private var updateSheetAutomatic = false
    private static let projectURL = URL(string: "https://github.com/xmz28/CarWithin")!
    private static let releasesURL = projectURL.appendingPathComponent("releases")
    private static let authorURL = URL(string: "https://v.douyin.com/x64M2NbYj0A/")!
    private var lines: [String] = []
    private var launchedTransportTest = false

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(true, animated: false)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        navigationController?.setNavigationBarHidden(false, animated: false)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !running { modeChanged() }
        maybeFirstAutoStartOnLaunch()
        DiagnosticUploader.shared.retryPending()
        refreshHandlebarVolume()
        presentLaunchAnnouncementIfNeeded()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.checkForUpdates(manual: false)
        }
        #if DEBUG
        if !launchedTransportTest, ProcessInfo.processInfo.arguments.contains("--test-same-device-transport") {
            launchedTransportTest = true
            revealSettings()
            testSameDeviceTransport()
        } else if !launchedTransportTest, ProcessInfo.processInfo.arguments.contains("--test-local-transport") {
            launchedTransportTest = true
            modeControl.selectedSegmentIndex = 1; modeChanged(); toggleReceiver()
        } else if !launchedTransportTest, let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--open-settings") {
            // Screenshots: --open-settings [display|screens|wifi|presets|vehicle|sound|output|web|log|lab|about|usage]
            launchedTransportTest = true
            revealSettings()
            let arguments = ProcessInfo.processInfo.arguments
            let pages: [String: () -> UIViewController] = [
                "display": displayPage, "screens": screensPage, "wifi": wifiPage, "presets": presetsPage,
                "vehicle": vehiclePage, "sound": soundPage, "output": headUnitPage,
                "tailing": { [unowned self] in self.headUnitOutput.selectedSegmentIndex = HeadUnitOutput.tailing.menuIndex; self.refreshVideoOutputSummary(); return self.headUnitPage() },
                "web": headUnitPage, "log": logPage, "lab": diagnosticsPage, "about": aboutPage,
                "usage": usagePage, "updates": aboutPage, "https": httpsSettingsPage,
                "thanks": { ContributionsViewController() }, "support": { DeveloperSupportViewController(openAlipayOnEntry: false) }, "support-auto": { DeveloperSupportViewController() },
                "support-info": { SupportInformationViewController() }]
            if arguments.indices.contains(index + 1), let make = pages[arguments[index + 1]] {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    self?.settingsNavigation?.pushViewController(make(), animated: false)
                    if arguments[index + 1] == "updates" { self?.checkForUpdates() }
                }
            } else if arguments.indices.contains(index + 1), arguments[index + 1] == "history" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    self?.showVersionHistory()
                }
            }
        }
        #endif
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "CarWithin"
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemGroupedBackground
        settingsBarButton = UIBarButtonItem(image: UIImage(systemName: "gearshape.fill"), style: .plain, target: self, action: #selector(toggleSettings))
        navigationItem.rightBarButtonItem = settingsBarButton
        navigationItem.rightBarButtonItem?.accessibilityLabel = CWL("设置")
        locationManager.delegate = self
        heading.font = .systemFont(ofSize: 32, weight: .bold)
        heading.numberOfLines = 0
        // 诊断：每 30 秒记一次内存，定位「用一会就被系统杀」（jetsam）。
        memoryLogTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self, self.running else { return }
            let app = Self.residentMB()
            let free = Self.availableMB()
            self.log(CWL("内存：App {1} MB · 可用 {2} MB", [String(describing: app), String(describing: free)]))
        }

        explanation.font = .preferredFont(forTextStyle: .body); explanation.textColor = .secondaryLabel; explanation.numberOfLines = 0
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let creditLine = "CarWithin \(appVersion)（天涯过客）"
        let basedLine = CWL("基于作者 V1.0.10 修改优化")
        let creditStyle = NSMutableParagraphStyle()
        creditStyle.alignment = .center
        creditStyle.lineSpacing = 2
        let creditText = NSMutableAttributedString(string: creditLine + "\n" + basedLine)
        let creditRange = NSRange(location: 0, length: creditText.length)
        let basedRange = NSRange(location: (creditLine as NSString).length + 1, length: (basedLine as NSString).length)
        creditText.addAttributes([
            .font: UIFont.preferredFont(forTextStyle: .subheadline),
            .foregroundColor: UIColor.secondaryLabel,
            .paragraphStyle: creditStyle
        ], range: creditRange)
        creditText.addAttributes([
            .font: UIFont.preferredFont(forTextStyle: .caption1),
            .foregroundColor: UIColor.tertiaryLabel
        ], range: basedRange)
        creditLabel.attributedText = creditText
        creditLabel.numberOfLines = 0
        creditLabel.textAlignment = .center
        creditLabel.adjustsFontForContentSizeCategory = true
        [heading, explanation, statusLabel, connectionHelp, networkSummary].forEach { $0.adjustsFontForContentSizeCategory = true; $0.lineBreakMode = .byWordWrapping }
        statusLabel.font = .preferredFont(forTextStyle: .headline); statusLabel.numberOfLines = 0
        statusLabel.textColor = .systemBlue
        let savedName = UserDefaults.standard.string(forKey: "receiverName")
        // Earlier default names follow the rename; a name the user typed is kept.
        let legacyDefaults: Set<String> = ["TDS Car Kit", "CarPlays"]
        nameField.text = savedName.map { legacyDefaults.contains($0) ? "CarWithin" : $0 } ?? "CarWithin"
        ipField.text = ReceiverConfiguration.localIPv4Addresses().first
        let selectedPreset = WiFiPresetStore.selected()
        ssidField.text = selectedPreset?.ssid ?? UserDefaults.standard.string(forKey: "wifiSSID")
        ssidField.addTarget(self, action: #selector(networkNameChanged), for: .editingChanged)
        ssidField.addTarget(self, action: #selector(loadWiFiPassword), for: .editingDidEnd)
        UserDefaults.standard.removeObject(forKey: "hotspotModeEnabled")
        channelField.text = String(Int(selectedPreset?.channel ?? UInt8(UserDefaults.standard.object(forKey: "wifiChannel") as? Int ?? 36)))
        openNetworkSwitch.isOn = selectedPreset?.isOpen ?? false
        channelField.keyboardType = .numberPad
        channelField.placeholder = CWL("默认 36，一般无需修改")
        bluetoothSetupSwitch.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
        modeControl.selectedSegmentIndex = UIDevice.current.userInterfaceIdiom == .phone ? 1 : 0
        modeControl.isHidden = UIDevice.current.userInterfaceIdiom == .phone
        modeControl.setEnabled(UIDevice.current.userInterfaceIdiom == .phone, forSegmentAt: 1)
        modeControl.setEnabled(UIDevice.current.userInterfaceIdiom == .phone, forSegmentAt: 2)
        modeControl.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
        connectionHelp.font = .preferredFont(forTextStyle: .body)
        connectionHelp.textColor = .secondaryLabel; connectionHelp.numberOfLines = 0
        receiverPicker.configuration = .bordered(); receiverPicker.showsMenuAsPrimaryAction = true
        let heroIcon = UIImageView(image: UIImage(systemName: "car.side.fill"))
        heroIcon.tintColor = .systemBlue
        heroIcon.contentMode = .scaleAspectFit
        heroIcon.widthAnchor.constraint(equalToConstant: 48).isActive = true
        heroIcon.heightAnchor.constraint(equalToConstant: 48).isActive = true
        let titleStack = UIStackView(arrangedSubviews: [heroIcon, heading])
        titleStack.axis = .horizontal; titleStack.alignment = .center; titleStack.spacing = 14
        let statusIcon = UIImageView(image: UIImage(systemName: "circle.fill"))
        statusIcon.tintColor = .systemBlue
        statusIcon.contentMode = .scaleAspectFit
        statusIcon.widthAnchor.constraint(equalToConstant: 9).isActive = true
        statusIcon.heightAnchor.constraint(equalToConstant: 9).isActive = true
        let statusRow = UIStackView(arrangedSubviews: [statusIcon, statusLabel])
        statusRow.axis = .horizontal; statusRow.alignment = .center; statusRow.spacing = 8
        statusRow.isLayoutMarginsRelativeArrangement = true
        statusRow.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12)
        statusRow.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.1)
        statusRow.layer.cornerRadius = 12; statusRow.layer.cornerCurve = .continuous
        startupHint.font = .preferredFont(forTextStyle: .footnote)
        startupHint.textColor = .secondaryLabel
        startupHint.numberOfLines = 0
        startupHint.adjustsFontForContentSizeCategory = true
        startupHint.isHidden = true
        // 顶部「本机 CarPlay + 版本」标题行已隐藏（版本号在「关于」页）。
        titleStack.isHidden = true
        heroStack = UIStackView(arrangedSubviews: [titleStack, creditLabel, explanation, statusRow, startupHint, connectionHelp, receiverPicker, networkSummary])
        heroStack.axis = .vertical; heroStack.spacing = 14
        heroStack.isLayoutMarginsRelativeArrangement = true
        heroStack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 22, leading: 20, bottom: 22, trailing: 20)
        heroStack.backgroundColor = .secondarySystemGroupedBackground
        heroStack.layer.cornerRadius = 24; heroStack.layer.cornerCurve = .continuous
        let stack = UIStackView(arrangedSubviews: [heroStack])
        configureSettingsControls()
        if #available(iOS 17.0, *) {
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _: UITraitCollection) in self.applyAppearance() }
        }
        applyAppearance()
        refreshVideoOutputSummary()

        startButton.configuration = .filled(); startButton.setTitle(CWL("启动本机 CarPlay"), for: .normal)
        startButton.addTarget(self, action: #selector(toggleReceiver), for: .touchUpInside)
        startButton.configuration?.cornerStyle = .large
        startButton.configuration?.image = UIImage(systemName: "play.fill")
        startButton.configuration?.imagePadding = 8
        startButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 18, leading: 24, bottom: 18, trailing: 24)
        heroStack.addArrangedSubview(startButton)
        setupOverviewCard()
        setupHomeChrome()
        stack.insertArrangedSubview(homeHeaderRow, at: 0)
        overviewContainer.translatesAutoresizingMaskIntoConstraints = false
        overviewContainer.addSubview(overviewCard)
        overviewCard.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            overviewCard.topAnchor.constraint(equalTo: overviewContainer.topAnchor),
            overviewCard.bottomAnchor.constraint(equalTo: overviewContainer.bottomAnchor),
            overviewCard.leadingAnchor.constraint(equalTo: overviewContainer.leadingAnchor),
            overviewCard.trailingAnchor.constraint(equalTo: overviewContainer.trailingAnchor)
        ])
        stack.addArrangedSubview(overviewContainer)
        stack.addArrangedSubview(homeStartRow)
        stack.addArrangedSubview(homeActionRow)
        stack.addArrangedSubview(homeUsageCard)

        let browserIcon = UIImageView(image: UIImage(systemName: "globe"))
        browserIcon.tintColor = .systemGreen; browserIcon.contentMode = .scaleAspectFit
        browserIcon.widthAnchor.constraint(equalToConstant: 22).isActive = true
        let browserTitle = UILabel(); browserTitle.text = CWL("局域网浏览器访问")
        browserTitle.font = .preferredFont(forTextStyle: .headline); browserTitle.adjustsFontForContentSizeCategory = true
        let browserHeader = UIStackView(arrangedSubviews: [browserIcon, browserTitle])
        browserHeader.spacing = 8; browserHeader.alignment = .center
        browserURLLabel.font = .monospacedSystemFont(ofSize: 15, weight: .semibold)
        browserURLLabel.adjustsFontSizeToFitWidth = true; browserURLLabel.minimumScaleFactor = 0.65
        browserURLLabel.textColor = .label
        browserViewersLabel.font = .preferredFont(forTextStyle: .footnote); browserViewersLabel.textColor = .secondaryLabel
        browserViewersLabel.numberOfLines = 0
        browserCopyButton.configuration = .tinted()
        browserCopyButton.configuration?.image = UIImage(systemName: "doc.on.doc")
        browserCopyButton.configuration?.imagePadding = 6
        browserCopyButton.setTitle(CWL("复制"), for: .normal)
        browserCopyButton.addTarget(self, action: #selector(copyVideoURL), for: .touchUpInside)
        browserCopyButton.setContentHuggingPriority(.required, for: .horizontal)
        browserCopyButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        let urlRow = UIStackView(arrangedSubviews: [browserURLLabel, browserCopyButton])
        urlRow.spacing = 10; urlRow.alignment = .center
        secureBrowserURLLabel.font = browserURLLabel.font
        secureBrowserURLLabel.adjustsFontSizeToFitWidth = true; secureBrowserURLLabel.minimumScaleFactor = 0.65
        secureBrowserCopyButton.configuration = .tinted()
        secureBrowserCopyButton.configuration?.image = UIImage(systemName: "doc.on.doc")
        secureBrowserCopyButton.configuration?.imagePadding = 6
        secureBrowserCopyButton.setTitle(CWL("复制"), for: .normal)
        secureBrowserCopyButton.addTarget(self, action: #selector(copySecureVideoURL), for: .touchUpInside)
        secureBrowserCopyButton.setContentHuggingPriority(.required, for: .horizontal)
        secureBrowserCopyButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        secureBrowserRow.addArrangedSubview(secureBrowserURLLabel)
        secureBrowserRow.addArrangedSubview(secureBrowserCopyButton)
        secureBrowserRow.spacing = 10; secureBrowserRow.alignment = .center
        var disclosure = UIButton.Configuration.plain()
        disclosure.title = CWL("HTTPS（低延迟）")
        disclosure.imagePlacement = .trailing
        disclosure.imagePadding = 6
        disclosure.contentInsets = .zero
        secureBrowserDisclosure.configuration = disclosure
        secureBrowserDisclosure.contentHorizontalAlignment = .leading
        secureBrowserDisclosure.addTarget(self, action: #selector(toggleHTTPSAddress), for: .touchUpInside)
        func caption(_ text: String) -> UILabel {
            let label = UILabel(); label.text = text
            label.font = .preferredFont(forTextStyle: .caption1); label.textColor = .secondaryLabel
            return label
        }
        browserCard.addArrangedSubview(browserHeader)
        browserCard.addArrangedSubview(caption(CWL("兼容模式（HTTP）")))
        browserCard.addArrangedSubview(urlRow)
        browserCard.addArrangedSubview(secureBrowserDisclosure)
        browserCard.addArrangedSubview(secureBrowserRow)
        browserCard.addArrangedSubview(browserViewersLabel)
        configureOutputCard(browserCard)
        stack.addArrangedSubview(browserCard)
        configureConnectionCard(carLifeCard, title: CWL("CarLife 连接"), symbol: "car.rear.fill", color: .systemGreen,
            instructions: CWL("让车机和 iPhone 连同一个 Wi-Fi。打开车机上的 CarLife，再启动本机 CarPlay。"),
            status: carLifeCardStatus)
        let carLifeSettings = UIButton(type: .system)
        carLifeSettings.configuration = .tinted()
        carLifeSettings.configuration?.title = CWL("连接设置")
        carLifeSettings.addAction(UIAction { [weak self] _ in self?.revealSettings(output: true) }, for: .touchUpInside)
        carLifeCard.addArrangedSubview(carLifeSettings)
        stack.addArrangedSubview(carLifeCard)

        configureConnectionCard(zeehoCard, title: "极核仪表连接", symbol: "scooter", color: .systemBlue,
            instructions: CWL("先确认手机已连仪表 Wi-Fi，再点顶部「一键诊断」检查链路。\n\n能出画面：直接点「启动本机 CarPlay」，不用开官方 App。\n\n出不了画面，按 3 步操作：\n① 打开极核官方 App，进仪表「投屏导航」\n② 把官方 App 从后台划掉（不是只回桌面）\n③ 回到 CarWithin，再点「一键诊断」或「启动本机 CarPlay」\n\n不做第 ① 步，仪表不会开放连接端口（10930），会报「连接被拒绝」。\n\n长时间自适应投屏不成功，可在「关于」内保存并发送一键诊断包给改版作者。"), status: zeehoCardStatus,
            onTitle: { [weak self] label in
                self?.zeehoCardTitleLabel = label
                self?.updateConnectionCardTitle()
            })
        zeehoStatsLabel.font = .preferredFont(forTextStyle: .footnote)
        zeehoStatsLabel.textColor = .secondaryLabel
        zeehoStatsLabel.numberOfLines = 0
        zeehoStatsLabel.adjustsFontForContentSizeCategory = true
        zeehoStatsLabel.isHidden = true
        zeehoCard.addArrangedSubview(zeehoStatsLabel)
        let zeehoSettings = UIButton(type: .system)
        zeehoSettings.configuration = .tinted()
        zeehoSettings.configuration?.title = CWL("连接设置")
        zeehoSettings.addAction(UIAction { [weak self] _ in self?.revealSettings(output: true) }, for: .touchUpInside)
        // 1.5.44：独立的「测试投屏」入口删除，诊断统一走顶部「一键诊断」。
        zeehoCard.addArrangedSubview(zeehoSettings)
        // 极核专版只保留浏览器、CarLife、AirPlay、极核；其他车型卡片不再加入首页。
        // 这些卡片对象仍保留给旧设置读取状态，但不再有入口。

        configureConnectionCard(airPlayCard, title: CWL("AirPlay 连接"), symbol: "airplayvideo", color: .systemBlue,
            instructions: CWL("接收设备与 iPhone 连同一 Wi-Fi。启动 CarPlay 后，可在这里选择设备。"),
            status: airPlayCardStatus)
        let routeTitle = UILabel()
        routeTitle.text = CWL("选择 AirPlay 设备")
        routeTitle.font = .preferredFont(forTextStyle: .body)
        routeTitle.adjustsFontForContentSizeCategory = true
        routeTitle.numberOfLines = 0
        airPlayRoutePicker.prioritizesVideoDevices = true
        airPlayRoutePicker.tintColor = .systemBlue
        airPlayRoutePicker.activeTintColor = .systemGreen
        airPlayRoutePicker.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.1)
        airPlayRoutePicker.layer.cornerRadius = 14
        airPlayRoutePicker.accessibilityLabel = routeTitle.text
        routeTitle.isAccessibilityElement = false
        NSLayoutConstraint.activate([
            airPlayRoutePicker.widthAnchor.constraint(equalToConstant: 44),
            airPlayRoutePicker.heightAnchor.constraint(equalToConstant: 44)
        ])
        let routeRow = UIStackView(arrangedSubviews: [routeTitle, airPlayRoutePicker])
        routeRow.alignment = .center
        routeRow.spacing = 8
        airPlayCard.addArrangedSubview(routeRow)
        airPlayRetryButton.configuration = .tinted()
        airPlayRetryButton.configuration?.title = CWL("重试 AirPlay")
        airPlayRetryButton.addAction(UIAction { [weak self] _ in self?.retryAirPlayTransport() }, for: .touchUpInside)
        airPlayRetryButton.isHidden = true
        airPlayCard.addArrangedSubview(airPlayRetryButton)
        stack.addArrangedSubview(airPlayCard)

        inlineVideoContainer.isHidden = true
        inlineVideoContainer.backgroundColor = .black
        inlineVideoContainer.clipsToBounds = true
        inlineVideoContainer.layer.cornerRadius = 20
        inlineVideoContainer.layer.cornerCurve = .continuous
        // 1.5.83：未投屏时的底图（日间白底/夜间黑底，随系统外观自动切换）。
        idlePreviewImageView.image = UIImage(named: "ZeehoIdlePreview")
        idlePreviewImageView.contentMode = .scaleAspectFill
        idlePreviewImageView.clipsToBounds = true
        idlePreviewImageView.isUserInteractionEnabled = false
        idlePreviewImageView.translatesAutoresizingMaskIntoConstraints = false
        inlineVideoContainer.addSubview(idlePreviewImageView)
        NSLayoutConstraint.activate([
            idlePreviewImageView.topAnchor.constraint(equalTo: inlineVideoContainer.topAnchor),
            idlePreviewImageView.leadingAnchor.constraint(equalTo: inlineVideoContainer.leadingAnchor),
            idlePreviewImageView.trailingAnchor.constraint(equalTo: inlineVideoContainer.trailingAnchor),
            idlePreviewImageView.bottomAnchor.constraint(equalTo: inlineVideoContainer.bottomAnchor)
        ])
        videoSurface.translatesAutoresizingMaskIntoConstraints = false
        restoreInlineVideoSurface()
        // 1.5.89：启动时视频层默认隐藏，未投屏时露出的必须是底图。
        videoSurface.isHidden = true
        videoHeight = inlineVideoContainer.heightAnchor.constraint(equalTo: inlineVideoContainer.widthAnchor,
                                                                    multiplier: displayAspectHeight)
        videoHeight.priority = .required
        videoHeight.isActive = true
        stack.insertArrangedSubview(inlineVideoContainer, at: 1)
        homePreviewPlaceholder.text = CWL("等待启动投屏")
        homePreviewPlaceholder.textColor = .label
        homePreviewPlaceholder.font = .systemFont(ofSize: 17, weight: .semibold)
        homePreviewPlaceholder.layer.shadowColor = UIColor.black.cgColor
        homePreviewPlaceholder.layer.shadowOpacity = 0.45
        homePreviewPlaceholder.layer.shadowRadius = 3
        homePreviewPlaceholder.layer.shadowOffset = CGSize(width: 0, height: 1)
        homePreviewPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        inlineVideoContainer.addSubview(homePreviewPlaceholder)
        NSLayoutConstraint.activate([
            // 1.5.85：文字放到预览框底部居中。
            homePreviewPlaceholder.centerXAnchor.constraint(equalTo: inlineVideoContainer.centerXAnchor),
            homePreviewPlaceholder.bottomAnchor.constraint(equalTo: inlineVideoContainer.bottomAnchor, constant: -4)
        ])
        homePreviewCaption.text = CWL("控制画面 · 可直接触控手机")
        homePreviewCaption.font = .preferredFont(forTextStyle: .footnote)
        homePreviewCaption.textColor = .secondaryLabel
        homePreviewCaption.adjustsFontForContentSizeCategory = true
        homePreviewCaption.isHidden = true
        stack.insertArrangedSubview(homePreviewCaption, at: 2)
        fullscreenButton.configuration = .filled()
        fullscreenButton.setTitle(nil, for: .normal)
        fullscreenButton.setImage(UIImage(systemName: "arrow.up.left.and.arrow.down.right"), for: .normal)
        fullscreenButton.configuration?.cornerStyle = .capsule
        fullscreenButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10)
        fullscreenButton.addTarget(self, action: #selector(showFullscreen), for: .touchUpInside)
        pictureInPictureButton.configuration = .filled()
        pictureInPictureButton.setTitle(nil, for: .normal)
        pictureInPictureButton.setImage(UIImage(systemName: "pip.enter"), for: .normal)
        pictureInPictureButton.configuration?.cornerStyle = .capsule
        pictureInPictureButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10)
        pictureInPictureButton.addTarget(self, action: #selector(startPictureInPicture), for: .touchUpInside)
        videoActions.addArrangedSubview(fullscreenButton)
        videoActions.addArrangedSubview(pictureInPictureButton)
        videoActions.axis = .horizontal
        videoActions.spacing = 8
        videoActions.translatesAutoresizingMaskIntoConstraints = false
        inlineVideoContainer.addSubview(videoActions)
        NSLayoutConstraint.activate([
            videoActions.topAnchor.constraint(equalTo: inlineVideoContainer.topAnchor, constant: 10),
            videoActions.trailingAnchor.constraint(equalTo: inlineVideoContainer.trailingAnchor, constant: -10),
            fullscreenButton.widthAnchor.constraint(equalToConstant: 40),
            fullscreenButton.heightAnchor.constraint(equalToConstant: 40),
            pictureInPictureButton.widthAnchor.constraint(equalToConstant: 40),
            pictureInPictureButton.heightAnchor.constraint(equalToConstant: 40)
        ])
        videoActions.isHidden = true
        testPatternPreview.contentMode = .scaleAspectFit
        testPatternPreview.backgroundColor = .black
        testPatternPreview.isUserInteractionEnabled = false
        testPatternPreview.isHidden = true
        testPatternPreview.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        testPatternPreview.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        testPatternPreview.translatesAutoresizingMaskIntoConstraints = false
        inlineVideoContainer.addSubview(testPatternPreview)
        NSLayoutConstraint.activate([
            testPatternPreview.topAnchor.constraint(equalTo: inlineVideoContainer.topAnchor),
            testPatternPreview.leadingAnchor.constraint(equalTo: inlineVideoContainer.leadingAnchor),
            testPatternPreview.trailingAnchor.constraint(equalTo: inlineVideoContainer.trailingAnchor),
            testPatternPreview.bottomAnchor.constraint(equalTo: inlineVideoContainer.bottomAnchor)
        ])
        logView.isEditable = false; logView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        logView.backgroundColor = .secondarySystemBackground; logView.layer.cornerRadius = 12
        logView.heightAnchor.constraint(equalToConstant: 220).isActive = true
        transportProbeButton.addTarget(self, action: #selector(testSameDeviceTransport), for: .touchUpInside)
        stack.axis = .vertical; stack.spacing = 12; stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = homeScroll
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.keyboardDismissMode = .interactive
        scroll.panGestureRecognizer.require(toFail: videoSurface.touchOwnershipGestureRecognizer)
        view.addSubview(scroll); scroll.addSubview(stack)
        let preferredWidth = stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -48)
        preferredWidth.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor), scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -10),
            stack.centerXAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerXAnchor),
            preferredWidth, stack.widthAnchor.constraint(lessThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor, constant: -48),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 720)
        ])
        setupBugReportButton()
        receiver.onLog = { [weak self] in self?.log($0) }; bluetooth.onLog = { [weak self] in self?.log($0) }
        handlebarVolume.onLog = { [weak self] message in self?.log(message) }
        handlebarVolume.onControl = { [weak self] control in
            guard let self else { return }
            self.receiver.press(control)
            if control == .siri { self.handlebarVolume.siriRequested() }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(handlebarVolumeChanged),
                                               name: .handlebarVolumeChanged, object: nil)
        NotificationCenter.default.addObserver(forName: .carWithinStartCasting, object: nil, queue: .main) { [weak self] _ in
            guard let self, !self.running else { return }
            self.toggleReceiver()
        }
        NotificationCenter.default.addObserver(forName: .carWithinStopCasting, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.running else { return }
            self.toggleReceiver()
        }
        receiver.onControlConnected = { [weak self] in self?.sameDevice.didConnectControl() }
        // 201：记录这次 CarPlay 走到哪一步（只记录，诊断结论用）。
        receiver.onCarPlayStage = { [weak self] stage in
            guard let self else { return }
            self.diagnosticCarPlayStageValue = max(self.diagnosticCarPlayStageValue, stage)
        }
        receiver.onCarPlayVideoStreamRequested = { [weak self] in
            self?.diagnosticCarPlayVideoRequestedValue = true
        }
        receiver.onVideo = { [weak self] data, codec in
            guard let self, self.running else { return }
            if self.outputMode == .airPlay { self.airPlayLastVideoAt = ProcessInfo.processInfo.systemUptime }
            // Nothing local is visible in the background without PiP: save the decoding work.
            // The browser output is fed before this callback and keeps running.
            if (self.pausesLocalPreviewWhenInactive && UIApplication.shared.applicationState != .active)
                || (UIApplication.shared.applicationState == .background && !self.pictureInPicture.canKeepSessionInBackground) {
                self.skippedLocalVideo = true; return
            }
            do {
                try self.videoSurface.enqueue(accessUnit: data, codec: codec)
                if !self.displayedVideo {
                    self.displayedVideo = true
                    self.diagnosticCarPlayFirstAt = Date()
                    self.refreshInlinePreview()
                    self.displayedVideo = true; self.statusLabel.text = self.testingCasting ? CWL("测试投屏中…") : CWL("正在显示 CarPlay")
                    self.homePreviewCaption.isHidden = !(self.outputMode.zeehoProfile != nil)
                    self.refreshHomeHeaderAndButtons()
                    self.clearStartupHint()
                    self.networkStartupTask?.cancel()
                    self.networkStartupTask = nil
                    self.videoActions.isHidden = false
                    self.pictureInPictureButton.isHidden = self.pausesLocalPreviewWhenInactive
                    self.refreshInlinePreview()
                    self.log(CWL("视频已送入本机显示层"))
                    if UIDevice.current.userInterfaceIdiom == .pad { self.showFullscreen() }
                    self.updatePictureInPicturePolicy()
                }
                self.pictureInPicture.sourceMayBeReady()
            } catch {
                self.statusLabel.text = CWL("视频显示异常")
                self.log(CWL("视频显示失败：{1}", [String(describing: error.localizedDescription)]))
            }
        }
        antBMS.onLog = { [weak self] in self?.log($0) }
        antBMS.onImage = { [weak self] image, configuration in
            self?.receiver.setBMSOverlay(image, configuration: configuration)
        }
        antBMS.attach(to: videoSurface)
        videoSurface.onLog = { [weak self] in self?.log($0) }
        videoSurface.onKeyframeNeeded = { [weak self] reason in
            guard let self else { return }
            if self.pausesLocalPreviewWhenInactive, UIApplication.shared.applicationState != .active { return }
            // In the background without PiP nothing is drawn locally; asking for keyframes then
            // would only bloat the browser stream with repeated IDRs.
            guard UIApplication.shared.applicationState != .background || self.pictureInPicture.canKeepSessionInBackground else { return }
            self.receiver.requestKeyFrame(reason: reason)
        }
        videoSurface.onTouches = { [weak self] points in
            self?.receiver.touches(source: "local", points)
            self?.refreshFullscreenExitButton()
        }
        receiver.onZeehoState = { [weak self] message in
            guard let self, self.running, self.outputMode.zeehoProfile != nil else { return }
            self.updateZeehoStatus(message)
        }
        receiver.onZeehoStats = { [weak self] fps, bitrate in
            guard let self, self.running, self.outputMode.zeehoProfile != nil else { return }
            self.updateZeehoStats(fps: fps, bitrate: bitrate)
        }
        receiver.onZeehoFrameSent = { [weak self] in
            guard let self else { return }
            self.diagnosticFrameCount &+= 1
            guard self.zeehoTestGroupIndex != nil else { return }
            self.zeehoTestFrameSent()
        }
        receiver.onZeehoDiagnosticState = { [weak self] shown in
            guard let self else { return }
            self.diagnosticInstrumentShowingPage = shown
            self.onDiagnosticInstrumentState?(shown)
        }
        receiver.onMotorcycleState = { [weak self] message in
            guard let self, self.running, self.outputMode.motorcycleProfile != nil else { return }
            self.updateMotorcycleStatus(message)
        }
        receiver.onCfmotoState = { [weak self] message in
            guard let self, self.running, self.outputMode.cfmoto else { return }
            self.updateCfmotoStatus(message)
        }
        receiver.onNinebotState = { [weak self] message in
            guard let self, self.running, self.outputMode.ninebotMode != nil else { return }
            self.updateNinebotStatus(message)
        }
        receiver.onTailingState = { [weak self] message in
            guard let self, self.running, self.outputMode == .tailing else { return }
            self.updateTailingStatus(message)
        }
        receiver.onCarLifeState = { [weak self] message in
            guard let self, self.running, self.outputMode == .carLife else { return }
            self.updateCarLifeStatus(message)
        }
        receiver.onBrowserDisplay = { [weak self] display, viewerID in self?.browserReportedDisplay(display, viewerID: viewerID) }
        receiver.onBrowserStruggling = { [weak self] peer, reason in self?.browserStruggling(peer: peer, reason: reason) }
        receiver.onCarUIRequested = { [weak self] in
            guard let self else { return }
            self.log(CWL("在 CarPlay 中点按了 CarWithin 车辆按钮"))
            self.hideFullscreen(); self.revealSettings()
        }
        receiver.onAirPlayReady = { [weak self] id in
            guard let self, self.airPlayStreamID == id else { return }
            self.airPlayReady = true
            self.startAirPlayTransport()
        }
        receiver.onVideoOutputState = { [weak self] message in
            self?.portStatus.text = message
            self?.browserViewersLabel.text = message
            if let self, self.outputMode == .airPlay, self.running, !self.airPlayReady { self.updateAirPlayStatus(message) }
        }
        pictureInPicture.onLog = { [weak self] in self?.log($0) }
        pictureInPicture.onFailure = { [weak self] in
            guard let self, self.running else { return }
            if UIApplication.shared.applicationState == .background {
                if !self.keepAlive.isRunning { self.stop() }
            } else {
                self.statusLabel.text = CWL("画中画未开启，可点「画中画」重试")
            }
        }
        pictureInPicture.onStopped = { [weak self] in
            guard let self, self.running else { return }
            if UIApplication.shared.applicationState == .background {
                if !self.keepAlive.isRunning { self.stop() }
            } else {
                self.resumeLocalVideo()
            }
        }
        keepAlive.onLog = { [weak self] in self?.log($0) }
        pictureInPicture.onRestore = { [weak self] in
            self?.hideFullscreen()
        }
        receiver.onFailure = { [weak self] reason in
            guard let self, self.running else { return }
            self.handleReceiverFailure(reason)
        }
        bluetooth.onFailure = { [weak self] message in
            self?.stop()
            self?.statusLabel.text = message
        }
        bluetooth.onAdvertising = { [weak self] in
            guard let self, self.running else { return }
            self.statusLabel.text = CWL("蓝牙广播已开启，正在等待 iPhone")
        }
        controlBrowser.onLog = { [weak self] in self?.log($0) }
        receiverBrowser.onLog = { [weak self] in self?.log($0) }
        receiverBrowser.onTargets = { [weak self] targets in
            guard let self, !self.running, self.modeControl.selectedSegmentIndex == 2 else { return }
            if let selected = self.remoteTarget, !targets.contains(selected) { self.remoteTarget = nil }
            self.receiverPicker.isEnabled = !targets.isEmpty
            self.receiverPicker.setTitle(self.remoteTarget.map { "\($0.name) · \($0.address)" }
                ?? (targets.isEmpty ? CWL("正在搜索 iPad 接收端…") : CWL("选择 iPad 接收端")), for: .normal)
            self.receiverPicker.menu = UIMenu(children: targets.map { target in
                UIAction(title: target.name, subtitle: "\(target.address):\(target.port)") { [weak self] _ in
                    self?.remoteTarget = target
                    self?.receiverPicker.setTitle("\(target.name) · \(target.address)", for: .normal)
                }
            })
        }
        sameDevice.onStage = { [weak self] message in
            guard let self, self.running, !self.displayedVideo else { return }
            if self.modeControl.selectedSegmentIndex == 2 {
                self.statusLabel.text = CWL("正在连接 iPad…")
            } else {
                self.statusLabel.text = CWL("正在连接 CarPlay…")
                self.scheduleStartupHint()
            }
        }
        sameDevice.onLog = { [weak self] in self?.log($0) }
        sameDevice.onFinished = { [weak self] message in
            self?.stop()
            self?.statusLabel.text = message
        }
        #if DEBUG
        // Clears screens recorded by automated tests with a simulated browser.
        if ProcessInfo.processInfo.arguments.contains("--reset-car-screens") {
            CarScreenStore.screens().forEach { CarScreenStore.remove($0.key) }
            refreshScreenMenu()
        }
        #endif
        wifiPathMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.lastWiFiPath != path {
                    self.lastWiFiPath = path
                    self.browserWiFiStability.invalidate()
                }
                _ = self.stableBrowserAddress(self.browserAddress)
                self.refreshNetworkAddresses()
                if self.autoReconnectWaiting, !self.running, !self.waitingForNetwork,
                   !self.autoReconnectStarting, !self.castPreflightInFlight,
                   AutoStartPolicy.shared.masterEnabled, self.onInstrumentNetwork() {
                    self.attemptAutoReconnect(reason: CWL("Wi-Fi 恢复"))
                }
            }
        }
        wifiPathMonitor.start(queue: DispatchQueue(label: "CarWithin.wifiPath"))
        loadIdentity()
        receiver.onZeehoBlackFrames = { [weak self] in
            self?.diagnosticBlackFrames += 1
            self?.handleBlackCarPlayOnce()
        }
        receiver.onZeehoCarPlayMissing = { [weak self] in self?.showCarPlayMissingOnce() }
        AutoStartCoordinator.shared.attach(
            onStart: { [weak self] reason in self?.handleAutoStart(reason: reason) },
            onStop: { [weak self] reason in self?.handleAutoStop(reason: reason) })
        AutoStartPolicy.shared.setReadinessCheck { [weak self] in self?.autoStartReadiness ?? false }
        zeehoWakeAutoStart.isOn = UserDefaults.standard.bool(forKey: "zeehoWakeAutoStart")
        zeehoWakeAutoStart.addTarget(self, action: #selector(zeehoWakeAutoChanged), for: .valueChanged)
        zeehoKeepMirrorSwitch.isOn = AutoStartPolicy.shared.autoWakeEnabled
        zeehoKeepMirrorSwitch.addTarget(self, action: #selector(zeehoKeepMirrorChanged), for: .valueChanged)
        autoReconnectSwitch.isOn = AutoStartPolicy.shared.masterEnabled
        autoReconnectSwitch.addTarget(self, action: #selector(autoReconnectSwitchChanged), for: .valueChanged)
        requirementSwitch.isOn = AutoStartPolicy.shared.requirement == .wifiAndBluetooth
        requirementSwitch.addTarget(self, action: #selector(requirementSwitchChanged), for: .valueChanged)
        autoStartOnLaunchSwitch.isOn = AutoStartPolicy.shared.autoStartOnLaunchEnabled
        autoStartOnLaunchSwitch.addTarget(self, action: #selector(autoStartOnLaunchSwitchChanged), for: .valueChanged)
        bluetoothWakeSwitch.isOn = AutoStartPolicy.shared.backgroundWakeEnabled && ZeehoWakeStore.load() != nil
        bluetoothWakeSwitch.addTarget(self, action: #selector(bluetoothWakeSwitchChanged), for: .valueChanged)
        updateCurrentWiFiName()
        updateInstrumentWiFiProbe()
        loadWiFiPassword()
        modeChanged()
        #if targetEnvironment(macCatalyst)
        log(CWL("正在 Mac Catalyst 上运行原生 UIKit 接收端"))
        #elseif targetEnvironment(simulator)
        log(CWL("模拟器无法验证蓝牙和 CoreAccessories 真机能力"))
        #else
        log(CWL("正在 iPhone/iPad 真机上运行"))
        #endif
        NotificationCenter.default.addObserver(self, selector: #selector(willResignActive), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(becameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(foregrounded), name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(backgrounded), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(airPlayAudioRouteChanged),
            name: AVAudioSession.routeChangeNotification, object: nil)
        updateTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.checkForUpdates(manual: false)
        }
    }
    deinit {
        ae6MemoryTimer?.invalidate()
        wifiPathMonitor.cancel()
        networkStartupTask?.cancel()
    }

    /// 1.6.13：只清极核当前输出可重建的画面缓存；其他输出和空闲状态完全不碰。
    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        guard running, outputMode.zeehoProfile != nil else { return }
        if isAE6ProMemoryWatch { ae6Pressure.recordTrim(at: ProcessInfo.processInfo.systemUptime) }
        let footprint = ProjectionMemory.footprintMiB().map(String.init) ?? "-"
        log(CWL("系统内存提醒：清理极核画面缓存 · 程序物理内存 {1} MB", [footprint]))
        receiver.discardZeehoRenderCaches()
    }

    /// 1.6.19：只在 AE6 Pro 投屏时每 10 秒判断一次；停止、换车型或识别不符时立刻停表。
    private func startAE6MemoryMonitorIfNeeded() {
        ae6MemoryTimer?.invalidate()
        ae6MemoryTimer = nil
        guard running, isAE6ProMemoryWatch else { return }
        ae6Pressure = AE6CachePressure()
        let timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] timer in
            guard let self, self.running, self.isAE6ProMemoryWatch else {
                timer.invalidate()
                self?.ae6MemoryTimer = nil
                return
            }
            let footprint = ProjectionMemory.footprintMiB()
            if self.ae6Pressure.shouldTrim(footprintMiB: footprint,
                                           now: ProcessInfo.processInfo.systemUptime) {
                self.log(CWL("AE6 Pro 程序物理内存持续偏高（{1} MB），请求清理画面缓存",
                             [footprint.map(String.init) ?? "-"]))
                self.receiver.discardZeehoRenderCaches()
            }
        }
        ae6MemoryTimer = timer
    }

    private func stopAE6MemoryMonitor() {
        ae6MemoryTimer?.invalidate()
        ae6MemoryTimer = nil
    }

    /// Presets are listed on their own settings page; refresh it if it is open.
    private func refreshWiFiPresetMenu() { reloadVisibleSettings() }
    private func applyWiFiPreset(_ preset: WiFiPreset) {
        WiFiPresetStore.select(preset.ssid)
        ssidField.text = preset.ssid
        channelField.text = String(preset.channel)
        openNetworkSwitch.isOn = preset.isOpen
        passwordField.text = ""
        passwordLoadedForSSID = nil
        loadWiFiPassword()
        refreshWiFiPresetMenu(); refreshNetworkSummary()
    }
    private func saveCurrentWiFiPreset() -> Bool {
        let ssid = ssidField.text ?? ""
        let channelText = channelField.text ?? ""
        let channel = channelText.isEmpty ? UInt8(36) : UInt8(channelText)
        guard !ssid.isEmpty, ssid.utf8.count <= 32, let channel, (1...196).contains(channel) else {
            passwordStatus.text = CWL("请输入有效的 Wi-Fi 名称和 1–196 的兼容信道。"); return false
        }
        let password = openNetworkSwitch.isOn ? "" : (passwordField.text ?? "")
        guard openNetworkSwitch.isOn || (8...63).contains(password.utf8.count) else {
            passwordStatus.text = CWL("Wi-Fi 密码需要 8–63 字节。"); return false
        }
        do {
            try WiFiCredentials.save(password, for: ssid)
            WiFiPresetStore.upsert(ssid: ssid, channel: channel, isOpen: openNetworkSwitch.isOn)
            passwordStatus.text = WiFiCredentials.isTemporary(for: ssid)
                ? WiFiCredentials.temporaryNotice : CWL("已保存 Wi-Fi 预设“{1}”", [String(describing: ssid)])
            refreshWiFiPresetMenu()
            return true
        } catch { passwordStatus.text = CWL("保存 Wi-Fi 预设失败：{1}", [String(describing: error.localizedDescription)]); return false }
    }
    @objc private func displaySettingChanged() {
        guard !running else { return }
        saveDisplaySettings()
        updateVideoAspect()
        reloadVisibleSettings()
    }
    private func saveDisplaySettings() {
        let defaults = UserDefaults.standard
        defaults.set(resolutionControl.selectedSegmentIndex, forKey: "displayResolutionIndex")
        defaults.set(aspectRatioControl.selectedTitle, forKey: "displayAspectRatio")
        defaults.set([0, 30, 60][max(0, frameRateControl.selectedSegmentIndex)], forKey: "displayMaxFPS")
        defaults.set(["auto", "h264", "h265"][max(0, codecControl.selectedSegmentIndex)], forKey: "videoCodec")
        defaults.set(sizeModeControl.selectedSegmentIndex, forKey: "displaySizeMode")
        defaults.set(ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM, forKey: "widthPhysicalMM")
        defaults.set(selectedPerformance.rawValue, forKey: "browserPerformance")
        defaults.set(autoRestartSwitch.isOn, forKey: "autoRestart")
        defaults.set(showTouchesSwitch.isOn, forKey: "showTouches")
        defaults.set(carButtonSwitch.isOn, forKey: "carButton")
    }
    private var selectedPerformance: BrowserPerformance { BrowserPerformance.allCases[max(0, performanceControl.selectedSegmentIndex)] }
    private var followsCarScreen: Bool { sizeModeControl.selectedSegmentIndex == 0 }
    /// The screen CWL("跟随车机") sizes for: reported in this run, else the ticked or latest saved one.
    private var targetScreen: CarScreen? { outputMode == .browser ? reportedScreen ?? CarScreenStore.preferred() : nil }

    /// Size, frame rate and codec for the next session from the settings, the known head-unit
    /// screen and any lighter level chosen by CWL("自动重启").
    private func planDisplay(for screen: CarScreen?) -> DisplayPlan {
        if let profile = outputMode.motorcycleProfile {
            let icon = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
            return DisplayPlan(width: profile.width, height: profile.height, fps: 30, codec: .h264, iconWidthMM: icon)
        }
        if let cfmoto = cfmotoProfile {
            let icon = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
            // 按偶数对齐：H.264 4:2:0 不接受 515 这样的奇数高度。
            return DisplayPlan(width: cfmoto.encodeWidth, height: cfmoto.encodeHeight,
                               fps: cfmoto.sourceFPS, codec: .h264, iconWidthMM: icon)
        }
        if let profile = zeehoEffectiveProfile {
            let icon = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
            let size: InstrumentFrameSize
            if let locked = zeehoTestLockedSize {
                // 测试投屏已完成识别：所有轮测都按锁定的尺寸走，车型/自动匹配不能再改。
                size = carPlaySourceSize(locked)
            } else if (testingCasting || zeehoTestRunning), zeehoSourcePreset == nil {
                // 识别阶段还不知道仪表尺寸：先用安全画布，拿到 0x10 后立即锁定实际尺寸。
                size = InstrumentFrameSize(width: 1024, height: 600)
            } else if let sourcePreset = zeehoSourcePreset {
                size = sourcePreset
            } else {
                // 全系自适应 / 一代屏 / 二代屏 / AE5i Pro：仪表上报尺寸后自动用上报尺寸做源画布，保证 1:1。
                let adaptive = outputMode == .zeehoAdaptive || outputMode == .zeeho || outputMode == .zeehoAE4i || outputMode == .zeehoAE5iPro || outputMode == .zeehoAE4Pro || outputMode == .zeehoAE8 || outputMode == .zeehoAE6 || outputMode == .zeehoAE2
                // 优先用手动匹配过的尺寸，其次用「测试投屏」学到的尺寸，最后才是车型默认值。
                size = (adaptive ? (zeehoAdaptiveSourceSize ?? Self.savedTestedSize()) : nil)
                    ?? (profile == .zeehoSEPlus ? selectedZeehoCanvas.size : profile.preferredSize)
            }
            return DisplayPlan(width: size.width, height: size.height, fps: selectedZeehoFrameRate.sourceFPS,
                               codec: .h264, iconWidthMM: icon)
        }
        if let mode = outputMode.ninebotMode {
            let icon = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
            let dimensions: (Int, Int)
            switch mode {
            case .fiveInch: dimensions = (NinebotOutput.width, NinebotOutput.height)
            case .sevenInch: dimensions = (NinebotOutput.sevenInchFormat.width, NinebotOutput.sevenInchFormat.height)
            case .fourThreeInch: dimensions = (NinebotOutput.fourThreeFormat.width * 2, NinebotOutput.fourThreeFormat.height * 2)
            }
            // CarPlay advertises at least 30 FPS. NinebotOutput limits the instrument independently.
            return DisplayPlan(width: dimensions.0, height: dimensions.1, fps: 30, codec: .h264, iconWidthMM: icon)
        }
        if outputMode == .tailing {
            // CarPlay requires at least 320 per side; render 2× the instrument then downsample.
            let icon = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
            return DisplayPlan(width: 960, height: 544, fps: 30, codec: .h264, iconWidthMM: icon)
        }
        let cap = selectedResolution()
        let portrait = UIDevice.current.userInterfaceIdiom == .pad && orientationControl.selectedSegmentIndex == 1
        var width = portrait ? cap.height : cap.width, height = portrait ? cap.width : cap.height
        var capArea = cap.width * cap.height
        if lightLevel >= 2 { capArea = min(capArea, 1280 * 720) }
        // CarLife head units decode H.264 up to 1080p and usually ask for 30 FPS.
        if outputMode != .browser { capArea = min(capArea, 1920 * 1080) }
        if followsCarScreen, let screen {
            width = screen.width; height = screen.height
        }
        // Scale down, keeping the aspect ratio, to the chosen maximum area and 3840 per side.
        var scale = min(1, (Double(capArea) / Double(width * height)).squareRoot(), 3840 / Double(max(width, height)))
        if outputMode != .browser {
            scale = min(scale, 1920 / Double(width), 1080 / Double(height))
        }
        width = max(320, Int(Double(width) * scale) / 2 * 2); height = max(320, Int(Double(height) * scale) / 2 * 2)
        if !followsCarScreen, let ratio = selectedAspectRatio {
            (width, height) = ReceiverConfiguration.fixedDisplaySize(area: capArea, ratio: ratio,
                maxWidth: outputMode == .browser ? 3840 : 1920,
                maxHeight: outputMode == .browser ? 3840 : 1080)
        }
        var fps: Int
        switch frameRateControl.selectedSegmentIndex {
        case 1: fps = 30
        case 2: fps = 60
        default: fps = screen.map { (1..<45).contains($0.refreshHz) ? 30 : 60 } ?? 60
        }
        if lightLevel >= 1 { fps = min(fps, 30) }
        if outputMode != .browser { fps = min(fps, 30) }
        var codec: VideoCodec
        switch codecControl.selectedSegmentIndex {
        case 1: codec = .h264
        case 2: codec = .h265
        default: codec = screen?.supportsH265 == true ? .h265 : .h264
        }
        if outputMode != .browser { codec = .h264 }
        let defaultIconWidth = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
        let iconWidth = followsCarScreen ? screen?.iconWidthMM ?? defaultIconWidth : defaultIconWidth
        return DisplayPlan(width: width, height: height, fps: fps, codec: codec, iconWidthMM: iconWidth)
    }
    private func refreshScreenMenu() { reloadVisibleSettings() }
    private var selectedAspectRatio: ReceiverConfiguration.AspectRatio? {
        ReceiverConfiguration.aspectRatios.first { $0.title == aspectRatioControl.selectedTitle }
    }
    private func selectedResolution() -> (width: Int, height: Int) {
        let options = ReceiverConfiguration.resolutions
        let index = resolutionControl.selectedSegmentIndex
        let option = options.indices.contains(index) ? options[index] : options[ReceiverConfiguration.defaultResolutionIndex]
        return (option.width, option.height)
    }
    private func reloadVisibleSettings() {
        (settingsNavigation?.topViewController as? SettingsPageController)?.reload()
    }
    private func updateVideoAspect() {
        antBMS.recordingVehicleName = headUnitOutput.selectedTitle
        if let profile = outputMode.zeehoProfile {
            let size = profile == .zeehoSEPlus ? selectedZeehoCanvas.size : profile.preferredSize
            antBMS.aspectRatio = CGFloat(size.width) / CGFloat(size.height)
        } else {
            antBMS.aspectRatio = outputMode == .ninebotSeven ? 1024 / 600 : outputMode == .ninebot43 ? 480 / 272 : 848 / 480
        }
        guard videoHeight != nil else { return }
        let plan = running ? (liveDisplay ?? planDisplay(for: targetScreen)) : planDisplay(for: targetScreen)
        let width = plan.width, height = plan.height
        videoHeight.isActive = false
        videoHeight = inlineVideoContainer.heightAnchor.constraint(equalTo: inlineVideoContainer.widthAnchor,
                                                           multiplier: CGFloat(height) / CGFloat(width))
        videoHeight.priority = .required
        videoHeight.isActive = true
    }
    @objc private func keepAliveChanged() {
        UserDefaults.standard.set(keepAliveSwitch.isOn, forKey: "backgroundKeepAlive")
        if !keepAliveSwitch.isOn { keepAlive.stop() }
        else if running, !diagnosticSessionActive, UIApplication.shared.applicationState == .active { keepAlive.start() }
        reloadVisibleSettings()
    }
    @objc private func locationKeepAliveChanged() {
        UserDefaults.standard.set(locationKeepAliveSwitch.isOn, forKey: "locationKeepAlive")
        if !locationKeepAliveSwitch.isOn { locationKeepAlive.stop() }
        else if running { locationKeepAlive.start() }
        reloadVisibleSettings()
    }
    @objc private func appearanceChanged() {
        UserDefaults.standard.set(appearanceControl.selectedSegmentIndex, forKey: "carPlayAppearance")
        applyAppearance()
    }
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if #unavailable(iOS 17.0) { applyAppearance() }
    }
    /// Sends the wanted day/night state; the receiver keeps it for the next session too.
    private func applyAppearance() {
        // iOS flips light/dark while taking the app-switcher snapshot; ignore changes off screen.
        guard UIApplication.shared.applicationState != .background else { return }
        let choice = ReceiverConfiguration.Appearance(rawValue: appearanceControl.selectedSegmentIndex) ?? .system
        let night: Bool
        switch choice {
        case .system: night = traitCollection.userInterfaceStyle == .dark
        case .light: night = false
        case .dark: night = true
        }
        receiver.setNightMode(night)
    }
    @objc private func videoOutputSettingChanged() {
        guard !running else { return }
        refreshVideoOutputSummary()
        (settingsNavigation?.topViewController as? SettingsPageController)?.refreshDetails()
    }
    @objc private func saveBrowserPorts() {
        guard !running, let browserPort else { return }
        let defaults = UserDefaults.standard
        if outputMode == .airPlay {
            defaults.set(Int(browserPort), forKey: "videoOutputPort")
            return
        }
        guard browserPortError == nil else { return }
        defaults.set(Int(browserPort), forKey: "videoOutputPort")
        if secureVideoOutputPortField.text?.isEmpty == false, let secureBrowserPort {
            defaults.set(Int(secureBrowserPort), forKey: "secureVideoOutputPort")
        } else {
            defaults.removeObject(forKey: "secureVideoOutputPort")
        }
    }
    @objc private func videoOutputToggled() {
        guard !running else { return }
        UserDefaults.standard.set(videoOutputSwitch.isOn, forKey: "videoOutputEnabled")
        refreshNetworkSummary()
        refreshVideoOutputSummary()
        reloadVisibleSettings()
    }
    private var browserAddress: String? {
        return ReceiverConfiguration.wifiIPv4Address()
            ?? (UIDevice.current.userInterfaceIdiom == .phone ? nil : ReceiverConfiguration.localIPv4Addresses().first)
    }
    private func portNumber(_ text: String?) -> UInt16? {
        guard let text, let port = UInt16(text), port > 0 else { return nil }
        return port
    }
    private var browserPort: UInt16? { portNumber(videoOutputPortField.text) }
    private var defaultSecurePort: UInt16 {
        guard let browserPort, browserPort < UInt16.max else { return 9889 }
        return browserPort + 1
    }
    private var secureBrowserPort: UInt16? {
        if secureVideoOutputPortField.text?.isEmpty != false { return defaultSecurePort }
        return portNumber(secureVideoOutputPortField.text)
    }
    private var browserPortError: String? {
        guard let browserPort else { return CWL("HTTP 端口请输入 1–65535。") }
        guard let secureBrowserPort else { return CWL("HTTPS 端口请输入 1–65535，或留空使用默认值。") }
        guard browserPort != secureBrowserPort else { return CWL("HTTP 和 HTTPS 端口不能相同。") }
        return nil
    }
    private var browserURL: String? {
        guard let address = browserAddress, let browserPort else { return nil }
        return "http://\(address):\(browserPort)"
    }
    private var localBrowserURL: URL? {
        browserPort.flatMap { URL(string: "http://127.0.0.1:\($0)/") }
    }
    private var secureBrowserURL: String? {
        guard let address = browserAddress, let port = secureBrowserPort, port != browserPort else { return nil }
        guard let host = HTTPSConfiguration.host(address: address) else { return nil }
        return "https://\(host):\(port)"
    }
    private func setupOverviewCard() {
        overviewCard.axis = .vertical
        overviewCard.spacing = 0
        overviewCard.isLayoutMarginsRelativeArrangement = true
        overviewCard.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 3, leading: 16, bottom: 3, trailing: 16)
        overviewCard.backgroundColor = .secondarySystemGroupedBackground
        overviewCard.layer.cornerRadius = 22
        overviewCard.layer.cornerCurve = .continuous

        vehicleSwitchButton.configuration = .plain()
        vehicleSwitchButton.configuration?.title = CWL("切换 ›")
        vehicleSwitchButton.configuration?.baseForegroundColor = .secondaryLabel
        vehicleSwitchButton.configuration?.contentInsets = .zero
        vehicleSwitchButton.showsMenuAsPrimaryAction = true
        vehicleSwitchButton.menu = makeVehicleMenu()
        overviewVehicleValue.font = .preferredFont(forTextStyle: .subheadline)
        overviewVehicleValue.adjustsFontForContentSizeCategory = true
        overviewVehicleValue.numberOfLines = 1
        overviewVehicleValue.adjustsFontSizeToFitWidth = true
        overviewVehicleValue.minimumScaleFactor = 0.72
        overviewVehicleValue.textAlignment = .right
        overviewVehicleValue.textColor = .label
        overviewVehicleValue.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        overviewCard.addArrangedSubview(overviewRow(name: CWL("车辆"), value: overviewVehicleValue, accessory: vehicleSwitchButton))

        overviewQualityValue.font = .preferredFont(forTextStyle: .subheadline)
        overviewQualityValue.adjustsFontForContentSizeCategory = true
        overviewQualityValue.numberOfLines = 1
        overviewQualityValue.adjustsFontSizeToFitWidth = true
        overviewQualityValue.minimumScaleFactor = 0.72
        overviewQualityValue.textAlignment = .right
        overviewQualityValue.textColor = .secondaryLabel
        overviewQualityValue.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        overviewCard.addArrangedSubview(overviewRow(name: CWL("画质"), value: overviewQualityValue))

        for (keyLabel, value) in [(overviewWiFiKeyLabel, overviewWiFiValue),
                                  (overviewBluetoothKeyLabel, overviewBluetoothValue)] {
            keyLabel.font = .preferredFont(forTextStyle: .subheadline)
            keyLabel.textColor = .secondaryLabel
            keyLabel.adjustsFontForContentSizeCategory = true
            keyLabel.setContentHuggingPriority(.required, for: .horizontal)
            value.font = .preferredFont(forTextStyle: .subheadline)
            value.adjustsFontForContentSizeCategory = true
            value.numberOfLines = 1
            value.adjustsFontSizeToFitWidth = true
            value.minimumScaleFactor = 0.72
            value.lineBreakMode = .byTruncatingMiddle
            value.textAlignment = .right
            value.textColor = .secondaryLabel
            value.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            overviewCard.addArrangedSubview(overviewRow(nameLabel: keyLabel, value: value))
        }

        for button in [overviewAutoStartButton, overviewAutoWakeButton, overviewBluetoothWakeButton] {
            button.configuration = .plain()
            button.configuration?.baseForegroundColor = .secondaryLabel
            button.configuration?.contentInsets = .zero
            button.contentHorizontalAlignment = .right
        }
        overviewAutoStartButton.addAction(UIAction { [weak self] _ in self?.toggleAutoReconnectFromHome() }, for: .touchUpInside)
        overviewAutoWakeButton.addAction(UIAction { [weak self] _ in self?.toggleAutoWakeFromHome() }, for: .touchUpInside)
        overviewBluetoothWakeButton.addAction(UIAction { [weak self] _ in self?.toggleBluetoothWakeFromHome() }, for: .touchUpInside)
        func autoLabel(_ title: String) -> UILabel {
            let label = UILabel()
            label.text = title
            label.font = .preferredFont(forTextStyle: .subheadline)
            label.textColor = .secondaryLabel
            label.adjustsFontForContentSizeCategory = true
            label.setContentHuggingPriority(.required, for: .horizontal)
            return label
        }
        func autoRow(_ left: String, _ leftButton: UIButton, _ right: String?, _ rightButton: UIButton?) -> UIStackView {
            let leftLabel = autoLabel(left)
            var views: [UIView] = [leftLabel, leftButton]
            let spacer = UIView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            views.append(spacer)
            if let right, let rightButton {
                let rightLabel = autoLabel(right)
                rightLabel.widthAnchor.constraint(equalToConstant: 60).isActive = true
                views.append(rightLabel)
                views.append(rightButton)
                rightButton.widthAnchor.constraint(equalToConstant: 72).isActive = true
            }
            leftLabel.widthAnchor.constraint(equalToConstant: 60).isActive = true
            leftButton.widthAnchor.constraint(equalToConstant: 72).isActive = true
            spacer.widthAnchor.constraint(greaterThanOrEqualToConstant: 12).isActive = true
            let row = UIStackView(arrangedSubviews: views)
            row.axis = .horizontal
            row.alignment = .center
            row.spacing = 6
            row.isLayoutMarginsRelativeArrangement = true
            row.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)
            return row
        }
        overviewCard.addArrangedSubview(autoRow(CWL("自动重连"), overviewAutoStartButton, CWL("自动唤醒"), overviewAutoWakeButton))

        overviewCard.isHidden = false
        overviewTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.refreshOverview()
        }
        RunLoop.main.add(overviewTimer!, forMode: .common)
    }

    private func overviewRow(name: String, value: UILabel, accessory: UIView? = nil) -> UIStackView {
        let key = UILabel()
        key.text = name
        key.font = .preferredFont(forTextStyle: .subheadline)
        key.textColor = .secondaryLabel
        key.adjustsFontForContentSizeCategory = true
        key.setContentHuggingPriority(.required, for: .horizontal)
        return overviewRow(nameLabel: key, value: value, accessory: accessory)
    }

    private func overviewRow(name: String, value: UIView, accessory: UIView? = nil) -> UIStackView {
        let key = UILabel()
        key.text = name
        key.font = .preferredFont(forTextStyle: .subheadline)
        key.textColor = .secondaryLabel
        key.adjustsFontForContentSizeCategory = true
        key.setContentHuggingPriority(.required, for: .horizontal)
        return overviewRow(nameLabel: key, value: value, accessory: accessory)
    }

    private func overviewRow(nameLabel: UILabel, value: UIView, accessory: UIView? = nil) -> UIStackView {
        let row = UIStackView(arrangedSubviews: [nameLabel, value])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 12
        row.isLayoutMarginsRelativeArrangement = true
        row.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)
        if let accessory {
            row.addArrangedSubview(accessory)
            accessory.setContentHuggingPriority(.required, for: .horizontal)
            accessory.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        return row
    }

    private func presentAutoStartSettings() {
        let controller = UINavigationController(rootViewController: VehicleAutoStartSettingsController(title: CWL("自动启动与唤醒")))
        (settingsNavigation ?? self).present(controller, animated: true)
    }

    /// 「启动 App 自动投屏」：每次启动只判定一次。
    private func maybeFirstAutoStartOnLaunch() {
        guard !didFirstAutoStart else { return }
        didFirstAutoStart = true
        guard showsUnifiedHome, outputMode.zeehoProfile != nil else { return }
        guard AutoStartPolicy.shared.autoStartOnLaunchEnabled, !running, !waitingForNetwork else { return }
        let wifiOK = ReceiverConfiguration.wifiIPv4Address() != nil || wifiSSIDLooksInstrument
        let snapshot = VehicleAutoStartManager.shared.snapshot
        let bleOK = snapshot.bleConnected || snapshot.classicConnected
        guard wifiOK else {
            log(CWL("[FIRST] 启动 App 自动投屏：仪表 Wi-Fi 未连接，本次不启动"))
            return
        }
        if bleOK {
            log(CWL("[FIRST] 启动 App 自动投屏：Wi-Fi 与蓝牙已就绪，自动开始"))
            performingAutoStart = true
            toggleReceiver()
            performingAutoStart = false
            return
        }
        log(CWL("[FIRST] 启动 App 自动投屏：蓝牙未连接，询问是否继续"))
        let alert = UIAlertController(
            title: CWL("仪表蓝牙未连接"),
            message: CWL("现在可以投屏，但自动重连、自动唤醒要等蓝牙连上后才生效。仍要启动投屏吗？"),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("确定"), style: .default) { [weak self] _ in
            guard let self else { return }
            // 按手动启动处理：只要求 Wi-Fi，不强制蓝牙。
            self.toggleReceiver()
        })
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        present(alert, animated: true)
    }

    private func toggleAutoReconnectFromHome() {
        guard outputMode.zeehoProfile != nil else { return }
        let next = !AutoStartPolicy.shared.masterEnabled
        if next {
            let snapshot = VehicleAutoStartManager.shared.snapshot
            guard snapshot.boundBLEUUID != nil || snapshot.boundClassicUID != nil else {
                alert(CWL("还没有绑定仪表蓝牙"), CWL("自动重连依赖仪表蓝牙，请先在「蓝牙绑定」里绑定。"))
                return
            }
        }
        AutoStartPolicy.shared.masterEnabled = next
        log(CWL("自动重连：{1}", [next ? CWL("开启") : CWL("关闭")]))
        refreshOverview()
    }

    private func toggleAutoWakeFromHome() {
        let next = !AutoStartPolicy.shared.autoWakeEnabled
        AutoStartPolicy.shared.autoWakeEnabled = next
        log(CWL("自动唤醒：{1}", [next ? CWL("开启") : CWL("关闭")]))
        refreshOverview()
    }

    private func toggleBluetoothWakeFromHome() {
        let snapshot = VehicleAutoStartManager.shared.snapshot
        let next = !AutoStartPolicy.shared.backgroundWakeEnabled
        if next {
            guard ZeehoWakeStore.load() != nil else {
                alert(CWL("还没有账号资料"), CWL("请先在「唤醒设置」里登录极核账号并获取唤醒密钥。"))
                return
            }
            guard snapshot.boundBLEUUID != nil || snapshot.boundClassicUID != nil else {
                alert(CWL("还没有绑定仪表蓝牙"), CWL("请先在「蓝牙绑定」里绑定车机蓝牙。"))
                return
            }
        }
        AutoStartPolicy.shared.backgroundWakeEnabled = next
        log(CWL("蓝牙唤醒 App：{1}", [next ? CWL("开启") : CWL("关闭")]))
        refreshOverview()
    }

    private func setupHomeChrome() {
        homeTitleLabel.attributedText = {
            let text = NSMutableAttributedString(string: "CarWithin", attributes: [
                .font: UIFont.systemFont(ofSize: 24, weight: .bold),
                .foregroundColor: UIColor.label
            ])
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.5.0"
            text.append(NSAttributedString(string: "  极核专版 · v\(version)", attributes: [
                .font: UIFont.systemFont(ofSize: 15, weight: .medium),
                .foregroundColor: UIColor.secondaryLabel
            ]))
            return text
        }()
        homeTitleLabel.adjustsFontForContentSizeCategory = true
        homeTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        homeStatusLabel.font = .systemFont(ofSize: 24, weight: .semibold)
        homeStatusLabel.textAlignment = .right
        homeStatusLabel.setContentHuggingPriority(.required, for: .horizontal)
        let spacer = UIView()
        homeHeaderRow.axis = .horizontal
        homeHeaderRow.alignment = .center
        homeHeaderRow.spacing = 12
        homeHeaderRow.addArrangedSubview(homeTitleLabel)
        homeHeaderRow.addArrangedSubview(spacer)
        homeHeaderRow.addArrangedSubview(homeStatusLabel)

        homeStartButton.configuration = .filled()
        homeStartButton.setTitle(CWL("启动投屏"), for: .normal)
        homeStartButton.addTarget(self, action: #selector(toggleReceiver), for: .touchUpInside)
        homeStartButton.configuration?.cornerStyle = .large
        homeStartButton.configuration?.image = UIImage(systemName: "play.fill")
        homeStartButton.configuration?.imagePadding = 8
        homeStartButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 11, leading: 18, bottom: 11, trailing: 18)

        homeTestButton.configuration = .tinted()
        homeTestButton.configuration?.title = CWL("一键诊断")
        homeTestButton.configuration?.baseForegroundColor = .systemBlue
        homeTestButton.configuration?.cornerStyle = .large
        homeTestButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 11, leading: 18, bottom: 11, trailing: 18)
        homeTestButton.addTarget(self, action: #selector(diagnosisButtonTapped), for: .touchUpInside)
        homeStartRow.axis = .horizontal
        homeStartRow.spacing = 10
        homeStartRow.distribution = .fillEqually
        homeStartRow.addArrangedSubview(homeStartButton)
        homeStartRow.addArrangedSubview(homeTestButton)

        for (button, title, action) in [
            (homeAboutButton, CWL("关于"), #selector(showAboutFromHome)),
            (homeSettingsButton, CWL("设置"), #selector(showSettingsFromHome))
        ] {
            button.configuration = .tinted()
            button.configuration?.title = title
            button.configuration?.cornerStyle = .large
            button.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14)
            button.addTarget(self, action: action, for: .touchUpInside)
        }
        homeActionRow.axis = .horizontal
        homeActionRow.spacing = 12
        homeActionRow.distribution = .fillEqually
        homeActionRow.addArrangedSubview(homeAboutButton)
        homeActionRow.addArrangedSubview(homeSettingsButton)

        homeUsageCard.axis = .vertical
        homeUsageCard.spacing = 5
        homeUsageCard.isLayoutMarginsRelativeArrangement = true
        homeUsageCard.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14)
        homeUsageCard.backgroundColor = .secondarySystemGroupedBackground
        homeUsageCard.layer.cornerRadius = 18
        homeUsageCard.layer.cornerCurve = .continuous

        let usageTitle = UILabel()
        usageTitle.text = CWL("使用说明")
        usageTitle.font = .preferredFont(forTextStyle: .subheadline)
        usageTitle.adjustsFontForContentSizeCategory = true
        let selfCheck = UIButton(type: .system)
        selfCheck.configuration = .bordered()
        selfCheck.configuration?.title = CWL("一键诊断")
        selfCheck.configuration?.baseForegroundColor = .systemOrange
        selfCheck.configuration?.cornerStyle = .capsule
        selfCheck.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
        selfCheck.addAction(UIAction { [weak self] _ in self?.presentOneClickDiagnosis() }, for: .touchUpInside)
        selfCheck.isHidden = true
        // 1.5.82：使用说明行居右新增「公告」按钮，随时查看最新公告。
        let homeAnnounceButton = UIButton(type: .system)
        homeAnnounceButton.configuration = .bordered()
        homeAnnounceButton.configuration?.title = CWL("公告")
        homeAnnounceButton.configuration?.baseForegroundColor = .systemBlue
        homeAnnounceButton.configuration?.cornerStyle = .capsule
        homeAnnounceButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
        homeAnnounceButton.addAction(UIAction { [weak self] _ in self?.presentAnnouncementPanel() }, for: .touchUpInside)
        // 1.5.88：使用说明卡片加「注意事项」按钮（内容 = 干净重连 7 步 + 提示）。
        let homeNoticeButton = UIButton(type: .system)
        homeNoticeButton.configuration = .bordered()
        homeNoticeButton.configuration?.title = CWL("注意事项")
        homeNoticeButton.configuration?.baseForegroundColor = .secondaryLabel
        homeNoticeButton.configuration?.cornerStyle = .capsule
        homeNoticeButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
        homeNoticeButton.addAction(UIAction { [weak self] _ in self?.presentNoticePanel() }, for: .touchUpInside)
        // 1.6.4：头部三件式——「使用说明」靠左、「公告」正中对齐卡片中线、「注意事项」靠右。
        let usageHeader = UIView()
        usageHeader.translatesAutoresizingMaskIntoConstraints = false
        for view: UIView in [usageTitle, selfCheck, homeAnnounceButton, homeNoticeButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            usageHeader.addSubview(view)
        }
        NSLayoutConstraint.activate([
            usageHeader.heightAnchor.constraint(equalToConstant: 30),
            usageTitle.leadingAnchor.constraint(equalTo: usageHeader.leadingAnchor),
            usageTitle.centerYAnchor.constraint(equalTo: usageHeader.centerYAnchor),
            homeAnnounceButton.centerXAnchor.constraint(equalTo: usageHeader.centerXAnchor),
            homeAnnounceButton.centerYAnchor.constraint(equalTo: usageHeader.centerYAnchor),
            homeNoticeButton.trailingAnchor.constraint(equalTo: usageHeader.trailingAnchor),
            homeNoticeButton.centerYAnchor.constraint(equalTo: usageHeader.centerYAnchor),
            selfCheck.trailingAnchor.constraint(equalTo: homeNoticeButton.leadingAnchor, constant: -8),
            selfCheck.centerYAnchor.constraint(equalTo: usageHeader.centerYAnchor)
        ])
        usageTitle.setContentCompressionResistancePriority(.required, for: .horizontal)
        homeUsageCard.addArrangedSubview(usageHeader)

        let steps = [
            CWL("投屏前，检查手机是否连上仪表 Wi-Fi，并关闭极核 App。"),
            CWL("自动重连/唤醒需要开启蓝牙，并在「蓝牙绑定」里绑定车机蓝牙，App 要保持后台运行；"),
            CWL("首次使用和无法正常投屏时，点「一键诊断」，对照「排查指南」解决；无法解决请点「一键提交 BUG 和建议」详细说明问题，待后续版本更新；"),
            CWL("如果正在投屏，诊断会先停掉，结束后不会自动恢复投屏；"),
            CWL("声音从手机或蓝牙出，仪表没声音，需要手动切换蓝牙输出；如果切不过去，到 设置-声音 里再试；"),
            CWL("更新和版本记录在「关于」页。")
        ]
        for (index, step) in steps.enumerated() {
            let label = UILabel()
            label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
            // 关键名词标红：关闭极核 App、仪表 Wi-Fi、蓝牙绑定、保持后台运行、一键诊断、排查指南、一键提交 BUG 和建议、关于。
            let redTerms = [
                CWL("关闭极核 App"), CWL("仪表 Wi-Fi"), CWL("蓝牙绑定"), CWL("保持后台运行"),
                CWL("一键诊断"), CWL("排查指南"), CWL("一键提交 BUG 和建议"), CWL("关于")
            ]
            let attributed = NSMutableAttributedString(string: step, attributes: [
                .font: UIFont.systemFont(ofSize: 12.5),
                .foregroundColor: UIColor.secondaryLabel
            ])
            for term in redTerms {
                var search = step.startIndex
                while let found = step.range(of: term, range: search..<step.endIndex) {
                    let nsRange = NSRange(found, in: step)
                    attributed.addAttribute(.foregroundColor, value: UIColor.systemRed, range: nsRange)
                    attributed.addAttribute(.font, value: UIFont.boldSystemFont(ofSize: 12.5), range: nsRange)
                    search = found.upperBound
                }
            }
            label.attributedText = attributed
            homeUsageCard.addArrangedSubview(label)
        }
        homeHeaderRow.isHidden = true
        homeActionRow.isHidden = true
        homeUsageCard.isHidden = true
        homeStartRow.isHidden = true
    }

    private func presentFailureSelfCheck() {
        let text = CWL("先做一次干净重连，按顺序，不要跳步：\n1 完全退出 CarWithin\n2 退出极核官方 App\n3 断开旁边其他手机与仪表的连接\n4 仪表关机再开机\n5 在仪表打开「投屏导航」\n6 手机连接仪表 Wi-Fi\n7 打开 CarWithin，只点一次「启动投屏」，不要连续点停止/启动\n\n仍不出画面：\n- 回到 CarWithin 点「一键诊断」，看问题出在网络还是 CarPlay。\n- 诊断通过：再点「启动投屏」。\n- 诊断失败：按结果处理，或到「关于」导出诊断包。\n\n提示：不做第 1–2 步，仪表可能还占着旧会话，表现为能连上但一直没画面。")
        let controller = UIViewController()
        controller.view.backgroundColor = .systemBackground
        controller.preferredContentSize = CGSize(width: 0, height: 500)
        let title = UILabel()
        title.text = CWL("失败自查")
        title.font = .preferredFont(forTextStyle: .headline)
        let body = UITextView()
        body.text = text
        body.font = .preferredFont(forTextStyle: .body)
        body.isEditable = false
        body.backgroundColor = .clear
        let close = UIButton(type: .system)
        close.configuration = .filled()
        close.configuration?.title = CWL("关闭")
        close.addAction(UIAction { [weak controller] _ in controller?.dismiss(animated: true) }, for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [title, body, close])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: controller.view.safeAreaLayoutGuide.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: controller.view.safeAreaLayoutGuide.bottomAnchor, constant: -20),
            body.heightAnchor.constraint(greaterThanOrEqualToConstant: 300)
        ])
        controller.modalPresentationStyle = .pageSheet
        (settingsNavigation ?? self).present(controller, animated: true)
    }

    @objc private func showAboutFromHome() {
        let controller = UINavigationController(rootViewController: aboutPage())
        // 关于页单独 present 时也要挂成当前 presenter，否则「检查更新/版本记录」
        // 会往已经 present 了关于页的 self 上 present，静默失败。
        settingsNavigation = controller
        present(controller, animated: true)
    }

    @objc private func showSettingsFromHome() {
        revealSettings()
    }

    private func refreshHomeHeaderAndButtons() {
        guard homeTitleLabel.superview != nil else { return }
        let testing = zeehoTestRunning || testingCasting
        if castPreflightInFlight {
            homeStatusLabel.text = CWL("正在连接仪表 Wi-Fi…")
            homeStatusLabel.textColor = .systemOrange
            homeStartButton.isEnabled = true
            homeStartButton.configuration?.title = CWL("取消连接")
            homeStartButton.configuration?.image = UIImage(systemName: "xmark")
            homeTestButton.isEnabled = false
            return
        }
        if testing {
            homeStatusLabel.text = CWL("测试中")
            homeStatusLabel.textColor = .systemOrange
            homeStartButton.configuration?.title = CWL("启动投屏")
            homeStartButton.isEnabled = false
            homeTestButton.configuration?.title = CWL("停止测试")
            homeTestButton.isEnabled = true
            return
        }
        // 自动重连：链路丢失后的等待态（不轮询，等事件）。
        if autoReconnectWaiting, !running {
            homeStatusLabel.text = CWL("信号源丢失 · 等待仪表回来")
            homeStatusLabel.textColor = .systemOrange
            homeStartButton.isEnabled = true
            homeStartButton.configuration?.title = CWL("取消等待")
            homeStartButton.configuration?.image = UIImage(systemName: "xmark")
            homeTestButton.configuration?.title = CWL("一键诊断")
            homeTestButton.isEnabled = false
            return
        }
        let runningState = running
        let waiting = waitingForNetwork
        switch castPhase {
        case .streaming:
            homeStatusLabel.text = castRetryText ?? CWL("投屏中")
            homeStatusLabel.textColor = castRetryText == nil ? .systemGreen : .systemOrange
        case .connecting:
            homeStatusLabel.text = castRetryText ?? CWL("正在连接仪表画面…")
            homeStatusLabel.textColor = .systemOrange
        case .failed(let message):
            homeStatusLabel.text = message.contains(CWL("连接失败")) ? CWL("仪表连接失败") : message
            homeStatusLabel.textColor = .systemRed
        case .idle:
            homeStatusLabel.text = runningState ? CWL("正在连接仪表画面…") : (waiting ? CWL("连接中") : CWL("未启动"))
            homeStatusLabel.textColor = runningState ? .systemOrange : (waiting ? .systemOrange : .secondaryLabel)
        }
        homeStartButton.isEnabled = true
        if runningState, castRetryText != nil {
            homeStartButton.configuration?.title = CWL("取消重连")
            homeStartButton.configuration?.image = UIImage(systemName: "xmark")
        } else {
            homeStartButton.configuration?.title = runningState ? CWL("停止投屏") : CWL("启动投屏")
            homeStartButton.configuration?.image = UIImage(systemName: runningState ? "stop.fill" : "play.fill")
        }
        homeTestButton.configuration?.title = CWL("一键诊断")
        homeTestButton.isEnabled = outputMode.zeehoProfile != nil
    }

    private var showsUnifiedHome: Bool {
        modeControl.selectedSegmentIndex != 2
    }

    private func refreshOverview() {
        guard Thread.isMainThread else { DispatchQueue.main.async { [weak self] in self?.refreshOverview() }; return }
        guard showsUnifiedHome else { overviewContainer.isHidden = true; return }
        overviewContainer.isHidden = false

        let localIP = ReceiverConfiguration.wifiIPv4Address()
        let wifiConnected = localIP != nil
        let isZeeho = outputMode.zeehoProfile != nil

        if isZeeho {
            let stored = zeehoDisplayModel
            let model = (stored != nil && !(stored == CWL("未知车型") || stored == CWL("未知型号"))) ? stored! : (recognizedZeehoModel ?? CWL("未知车型"))
            let fixed = effectiveZeehoPreset?.description
            let actual = meterSizeText
            let shownSize = actual ?? fixed
            let testSuffix = meterIsTestFixture ? CWL(" · 测试仪表") : ""
            if let actual, let fixed, actual != fixed {
                overviewVehicleValue.text = "\(model) · \(actual) · ⚠️\(testSuffix)"
            } else {
                overviewVehicleValue.text = (shownSize.map { "\(model) · \($0)" } ?? "\(model) · " + CWL("分辨率未获取")) + testSuffix
            }
            let targetFPS = selectedZeehoAE4iFrameRate.rawValue
            let fpsText = currentZeehoFPS.map {
                String(format: "%.1f/%d FPS", $0, targetFPS)
            } ?? "—/\(targetFPS) FPS"
            let bitrate = selectedZeehoAE4iBitrate == .auto
                ? CWL("自动")
                : "\(selectedZeehoAE4iBitrate.rawValue)M"
            let codec = zeehoFormatControl.selectedSegmentIndex == 1 ? "JPEG" : "H.264"
            let profile = selectedZeehoAE4iEncodeProfile.title
            overviewQualityValue.text = "\(fpsText) · \(bitrate) · \(codec) · \(profile)"
            overviewWiFiKeyLabel.text = CWL("仪表WiFi")
            overviewBluetoothKeyLabel.text = CWL("仪表蓝牙")
            let ssid = WiFiPresetStore.selected()?.ssid ?? ssidField.text ?? ""
            // 用 SSID 尾号给扫描列表排序（如 ZEEHO-049908 → 049908）。
            if let hint = ssid.split(separator: "-").last.map(String.init), hint.count >= 4 {
                VehicleAutoStartManager.shared.expectedNameHint = hint
            }
            let wifiStateText: String
            let wifiColor: UIColor
            if running, localIP != nil {
                // 投屏中 10930 被自己的会话占着，探测会误报；直接按“已连接”显示。
                wifiStateText = CWL("已连接")
                wifiColor = .systemGreen
            } else if localIP != nil, instrumentWiFiProbeOK {
                wifiStateText = CWL("已连接")
                wifiColor = .systemGreen
            } else if let ip = localIP, instrumentWiFiProbeSettled {
                wifiStateText = CWL("其他 Wi-Fi · ") + ip
                wifiColor = .systemOrange
            } else if localIP != nil {
                wifiStateText = CWL("已连接（验真中）")
                wifiColor = .systemOrange
            } else if wifiSSIDLooksInstrument {
                wifiStateText = CWL("已连接 · 无 IP")
                wifiColor = .systemOrange
            } else {
                wifiStateText = CWL("未连接")
                wifiColor = .systemRed
            }
            overviewWiFiValue.text = ssid.isEmpty ? wifiStateText : "\(ssid) · \(wifiStateText)"
            overviewWiFiValue.textColor = wifiColor
            let snapshot = VehicleAutoStartManager.shared.snapshot
            let bluetoothName = snapshot.boundBLEName ?? snapshot.boundClassicName
            let bluetoothConnected = snapshot.bleConnected || snapshot.classicConnected
            let bluetoothNeeded = needsBluetoothForCasting
            if bluetoothName == nil, !bluetoothNeeded {
                overviewBluetoothValue.text = CWL("未绑定（可选）")
                overviewBluetoothValue.textColor = .secondaryLabel
            } else {
                overviewBluetoothValue.text = (bluetoothName ?? CWL("未绑定"))
                    + (bluetoothName == nil ? "" : " · " + (bluetoothConnected ? CWL("已连接") : CWL("未连接")))
                overviewBluetoothValue.textColor = bluetoothConnected ? .systemGreen : .systemRed
            }
            overviewAutoStartButton.isEnabled = true
            overviewAutoStartButton.configuration?.title = AutoStartPolicy.shared.masterEnabled ? CWL("打开") : CWL("关闭")
            overviewAutoStartButton.configuration?.baseForegroundColor = AutoStartPolicy.shared.masterEnabled ? .systemGreen : .secondaryLabel
            overviewAutoWakeButton.isEnabled = true
            overviewAutoWakeButton.configuration?.title = AutoStartPolicy.shared.autoWakeEnabled ? CWL("打开") : CWL("关闭")
            overviewAutoWakeButton.configuration?.baseForegroundColor = AutoStartPolicy.shared.autoWakeEnabled ? .systemGreen : .secondaryLabel
            let bound = snapshot.boundBLEUUID != nil || snapshot.boundClassicUID != nil
            let logged = ZeehoWakeStore.load() != nil
            overviewBluetoothWakeButton.isEnabled = true
            if !logged {
                overviewBluetoothWakeButton.configuration?.title = CWL("未登录")
                overviewBluetoothWakeButton.configuration?.baseForegroundColor = .secondaryLabel
            } else if !bound {
                overviewBluetoothWakeButton.configuration?.title = CWL("未绑定")
                overviewBluetoothWakeButton.configuration?.baseForegroundColor = .secondaryLabel
            } else {
                let wakeOn = AutoStartPolicy.shared.backgroundWakeEnabled
                overviewBluetoothWakeButton.configuration?.title = wakeOn ? CWL("打开") : CWL("关闭")
                overviewBluetoothWakeButton.configuration?.baseForegroundColor = wakeOn ? .systemGreen : .secondaryLabel
            }
            autoReconnectSwitch.isOn = AutoStartPolicy.shared.masterEnabled
            requirementSwitch.isOn = AutoStartPolicy.shared.requirement == .wifiAndBluetooth
            autoStartOnLaunchSwitch.isOn = AutoStartPolicy.shared.autoStartOnLaunchEnabled
            bluetoothWakeSwitch.isOn = AutoStartPolicy.shared.backgroundWakeEnabled && logged
        } else {
            let quality = [resolutionControl.selectedTitle, frameRateControl.selectedTitle, codecControl.selectedTitle]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            overviewQualityValue.text = quality.isEmpty ? "—" : quality
            overviewWiFiKeyLabel.text = CWL("WiFi")
            overviewBluetoothKeyLabel.text = CWL("蓝牙")
            overviewWiFiValue.text = localIP.map { "\($0) · " + CWL("已连接") } ?? CWL("未连接")
            overviewWiFiValue.textColor = wifiConnected ? .systemGreen : .systemRed
            switch outputMode {
            case .browser:
                overviewVehicleValue.text = (browserURL ?? CWL("浏览器")) + " · " + CWL("局域网")
                overviewBluetoothValue.text = "—"
                overviewBluetoothValue.textColor = .secondaryLabel
            case .carLife:
                let address = carLifeAddressField.text?.isEmpty == false ? carLifeAddressField.text! : CWL("未设置地址")
                overviewVehicleValue.text = "CarLife · \(address)"
                overviewBluetoothValue.text = "—"
                overviewBluetoothValue.textColor = .secondaryLabel
            case .airPlay:
                let device = UserDefaults.standard.string(forKey: Self.lastAirPlayDeviceKey) ?? CWL("未选择设备")
                overviewVehicleValue.text = "AirPlay · \(device)"
                let routes = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portName)
                overviewBluetoothValue.text = routes.isEmpty ? "—" : routes.joined(separator: " / ")
                overviewBluetoothValue.textColor = routes.isEmpty ? .secondaryLabel : .systemGreen
            default:
                overviewVehicleValue.text = outputMode.title
                overviewBluetoothValue.text = "—"
                overviewBluetoothValue.textColor = .secondaryLabel
            }
            overviewAutoStartButton.isEnabled = false
            overviewAutoStartButton.configuration?.title = "—"
            overviewAutoStartButton.configuration?.baseForegroundColor = .secondaryLabel
            overviewAutoWakeButton.isEnabled = false
            overviewAutoWakeButton.configuration?.title = "—"
            overviewAutoWakeButton.configuration?.baseForegroundColor = .secondaryLabel
            overviewBluetoothWakeButton.isEnabled = false
            overviewBluetoothWakeButton.configuration?.title = "—"
            overviewBluetoothWakeButton.configuration?.baseForegroundColor = .secondaryLabel
        }
        refreshHomeHeaderAndButtons()
    }

    private func makeVehicleMenu() -> UIMenu {
        let direct = [HeadUnitOutput.browser, .carLife, .airPlay].map { mode in
            UIAction(title: mode.title, state: outputMode == mode ? .on : .off) { [weak self] _ in
                self?.choose(mode)
            }
        }
        let auto = UIAction(title: CWL("极核自动识别"), state: outputMode.zeehoProfile != nil && zeehoStartMode == .auto ? .on : .off) { [weak self] _ in
            self?.selectZeehoMode(.auto, model: nil)
        }
        let adaptive = UIAction(title: CWL("极核（兼容自适应，较慢）"), state: outputMode.zeehoProfile != nil && zeehoStartMode == .adaptive ? .on : .off) { [weak self] _ in
            self?.selectZeehoMode(.adaptive, model: nil)
        }
        let modelMenus: [UIMenu] = ZeehoModelCatalog.series.map { series in
            let actions = series.variants.map { variant -> UIAction in
                UIAction(title: variant,
                         state: outputMode.zeehoProfile != nil && zeehoStartMode == .model && zeehoDisplayModel == variant ? .on : .off) { [weak self] _ in
                    self?.selectZeehoMode(.model, model: variant)
                }
            }
            return UIMenu(title: series.title, children: actions)
        }
        let directSection = UIMenu(title: CWL("直接输出"), options: .displayInline, children: direct)
        let zeehoSection = UIMenu(title: "", options: .displayInline, children: [auto, adaptive] + modelMenus)
        return UIMenu(title: CWL("车型"), children: [directSection, zeehoSection])
    }

    private func selectZeehoMode(_ mode: ZeehoStartMode, model: String?) {
        guard !running else {
            alert(CWL("正在投屏"), CWL("请先停止投屏，再切换车型。"))
            return
        }
        zeehoStartMode = mode
        zeehoDisplayModel = mode == .model ? model : nil
        zeehoAE8Use720 = false
        zeehoAdaptiveSourceSize = zeehoSourcePreset
        zeehoAdaptiveAttemptIndex = 0
        zeehoAdaptiveAutoMatched = zeehoSourcePreset != nil && mode != .adaptive
        if let index = HeadUnitOutput.menuOrder.firstIndex(of: .zeehoAdaptive), outputMode != .zeehoAdaptive {
            headUnitOutput.selectedSegmentIndex = index
            headUnitOutputChanged()
        }
        saveHeadUnitOutput()
        vehicleSwitchButton.menu = makeVehicleMenu()
        refreshOverview()
    }

    private func selectZeehoModel(_ name: String?) {
        if let name {
            selectZeehoMode(.model, model: name)
        } else {
            selectZeehoMode(.auto, model: nil)
        }
    }

    private func presentOutputModePicker() {
        guard !running else {
            alert(CWL("正在投屏"), CWL("请先停止投屏，再切换车型。"))
            return
        }
        let sheet = UIAlertController(title: CWL("车型"), message: CWL("选择输出方式"), preferredStyle: .actionSheet)
        for mode in [HeadUnitOutput.browser, .carLife, .airPlay, .zeehoAdaptive] {
            sheet.addAction(UIAlertAction(title: mode.title, style: .default) { [weak self] _ in
                guard let self, let index = HeadUnitOutput.menuOrder.firstIndex(of: mode) else { return }
                self.headUnitOutput.selectedSegmentIndex = index
                self.headUnitOutputChanged()
                self.saveHeadUnitOutput()
                self.refreshOverview()
            })
        }
        if outputMode.zeehoProfile != nil {
            sheet.addAction(UIAlertAction(title: CWL("极核车型…"), style: .default) { [weak self] _ in
                self?.presentZeehoVehiclePicker()
            })
        }
        sheet.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = overviewContainer
            popover.sourceRect = CGRect(x: 1, y: 1, width: 1, height: 1)
        }
        present(sheet, animated: true)
    }

    private func presentZeehoVehiclePicker() {
        guard !running else {
            alert(CWL("正在投屏"), CWL("请先停止投屏，再切换车型。"))
            return
        }
        let choices: [(String, String?)] = [
            (CWL("自动识别（推荐）"), nil),
            ("AE4i Pro+", "AE4i Pro+"),
            ("AE6", "AE6"),
            ("AE8 MY25", "AE8 MY25"),
            ("AE5i", "AE5i"),
            ("AE5i Pro", "AE5i Pro"),
            ("AE4 Pro", "AE4 Pro"),
            ("AE4 MAX", "AE4 MAX"),
            ("AE3", "AE3"),
            ("AE3 Pro", "AE3 Pro"),
            (CWL("未知车型"), CWL("未知车型"))
        ]
        let sheet = UIAlertController(title: CWL("切换车型"), message: CWL("车型决定默认画面规格；最终以仪表实际上报为准。"), preferredStyle: .actionSheet)
        for (title, value) in choices {
            sheet.addAction(UIAlertAction(title: title, style: .default) { [weak self] _ in
                self?.zeehoDisplayModel = value
                self?.refreshOverview()
            })
        }
        sheet.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = overviewCard
            popover.sourceRect = CGRect(x: 1, y: 1, width: 1, height: 1)
        }
        present(sheet, animated: true)
    }

    private func configureOutputCard(_ card: UIStackView) {
        card.axis = .vertical
        card.spacing = 10
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 16, leading: 18, bottom: 16, trailing: 18)
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 20
        card.layer.cornerCurve = .continuous
    }

    // MARK: 车型选择（品牌 → 车型）、状态行、日志导出

    private enum HeadUnitBrand: Int, CaseIterable {
        case ninebot, zeeho, cfmoto, tailing, motorcycle

        var title: String {
            switch self {
            case .ninebot: return CWL("九号")
            case .zeeho: return CWL("极核")
            case .cfmoto: return CWL("春风")
            case .tailing: return CWL("台铃")
            case .motorcycle: return CWL("摩托（实验）")
            }
        }
        var symbol: String {
            switch self {
            case .ninebot, .zeeho: return "scooter"
            case .cfmoto: return "car.fill"
            case .tailing: return "car"
            case .motorcycle: return "bicycle"
            }
        }
        var color: UIColor {
            switch self {
            case .ninebot: return .systemGreen
            case .zeeho: return .systemBlue
            case .cfmoto: return .systemTeal
            case .tailing: return .systemOrange
            case .motorcycle: return .systemPurple
            }
        }
    }

    private func brand(of mode: HeadUnitOutput) -> HeadUnitBrand {
        switch mode {
        case .ninebot, .ninebotSeven, .ninebot43: return .ninebot
        case .zeeho, .zeehoAE4i, .zeehoAE4Max25, .zeehoSEPlus, .zeehoAE2, .zeehoAdaptive, .zeehoAE5iPro, .zeehoAE4Pro, .zeehoAE8, .zeehoAE6: return .zeeho
        case .cfmoto5, .cfmoto62, .cfmoto700MT, .cfmoto800MT, .cfmoto675SRR: return .cfmoto
        case .tailing: return .tailing
        default: return .motorcycle
        }
    }

    /// 推荐车型：按仪表上报分辨率选最合适的一档。
    private var recommendedModel: HeadUnitOutput? {
        guard let sizeText = meterSizeText else { return nil }
        if let exact = Self.model(for: sizeText) { return exact }
        if let profile = outputMode.zeehoProfile, let size = Self.parseFrameSize(sizeText),
           profile.outputSize(for: size) != nil { return outputMode }
        return .zeehoAE4i
    }

    private static func parseFrameSize(_ text: String) -> InstrumentFrameSize? {
        let parts = text.split(separator: "×")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else { return nil }
        return InstrumentFrameSize(width: w, height: h)
    }

    /// 一键切换到推荐车型并重启。
    private func applyRecommendedModel() {
        guard let target = recommendedModel, target != outputMode,
              let index = HeadUnitOutput.menuOrder.firstIndex(of: target) else { return }
        headUnitOutput.selectedSegmentIndex = index
        headUnitOutputChanged()
        log(CWL("已按仪表上报 {1} 切到「{2}」", [meterSizeText ?? "-", target.title]))
        guard running else { return }
        stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, !self.running else { return }
            self.toggleReceiver()
        }
    }

    /// 根据当前车型能否接受仪表上报尺寸，决定是否显示“切换”提示。
    private func refreshModelMismatchHint() {
        guard let fix = zeehoFixButton else { return }
        guard outputMode != .zeehoAdaptive else { fix.isHidden = true; return }
        var shouldShow = false
        if let sizeText = meterSizeText, let size = Self.parseFrameSize(sizeText),
           let profile = outputMode.zeehoProfile, profile.outputSize(for: size) == nil {
            shouldShow = true
        }
        guard shouldShow, let target = recommendedModel, target != outputMode else {
            fix.isHidden = true
            return
        }
        fix.setTitle(CWL("仪表到 {1}，当前车型不支持；点此切到「{2}」", [meterSizeText ?? "-", target.title]), for: .normal)
        fix.isHidden = false
    }

    /// 车型简称：去掉品牌前缀，避免下拉行被撑成多行。
    private func shortTitle(_ mode: HeadUnitOutput) -> String {
        let title = mode.title
        let brand = brand(of: mode).title
        for prefix in [brand, CWL("摩托")] where !prefix.isEmpty {
            if title.hasPrefix(prefix) {
                let rest = title.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty { return rest }
            }
        }
        return title
    }

    /// 品牌 → 车型的原生下拉菜单。
    private func rebuildModelMenu() {
        modelMenuButton.configuration?.title = shortTitle(outputMode)
        if running {
            // 投屏中不允许改车型：直接给提示 + 停止按钮，避免会话参数与新车型打架。
            modelMenuButton.menu = UIMenu(title: "", children: [
                UIAction(title: CWL("当前正在投屏，请先停止投屏再修改车型"), attributes: .disabled) { _ in },
                UIAction(title: CWL("停止投屏"), image: UIImage(systemName: "stop.fill"), attributes: .destructive) { [weak self] _ in
                    self?.stop()
                }
            ])
            return
        }
        let directTitles: [HeadUnitOutput] = [.browser, .carLife, .airPlay]
        let directItems = directTitles.map { mode in
            UIAction(title: mode.title, state: outputMode == mode ? .on : .off) { [weak self] _ in
                self?.choose(mode)
            }
        }
        var children: [UIMenuElement] = [UIMenu(title: CWL("直接输出"), options: .displayInline, children: directItems)]
        for brand in HeadUnitBrand.allCases {
            let items = HeadUnitOutput.menuOrder
                .filter { self.brand(of: $0) == brand }
                .map { mode in
                    UIAction(title: mode.title, state: outputMode == mode ? .on : .off) { [weak self] _ in
                        self?.choose(mode)
                    }
                }
            guard !items.isEmpty else { continue }
            children.append(UIMenu(title: brand.title,
                                   image: UIImage(systemName: brand.symbol),
                                   children: items))
        }
        modelMenuButton.menu = UIMenu(title: "", children: children)
    }

    private func choose(_ mode: HeadUnitOutput) {
        guard let index = HeadUnitOutput.menuOrder.firstIndex(of: mode) else { return }
        headUnitOutput.selectedSegmentIndex = index
        headUnitOutputChanged()
        vehicleSwitchButton.menu = makeVehicleMenu()
        // 留在当前「输出设置」页，不跳回主菜单。
    }

    // MARK: 极核卡片：标题与实时状态

    private func updateConnectionCardTitle() {
        rebuildModelMenu()
        let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "-"
        ProtocolTrace.shared.setContext(CWL("车型：{1} / 版本 {2} / 本机 {3} / 仪表 {4} / Wi-Fi {5}", [
            outputMode.title, version,
            ReceiverConfiguration.wifiIPv4Address() ?? "-",
            usesAutomaticZeehoAddress ? CWL("自动查找") : (activeZeehoAddressField.text ?? "-"),
            WiFiPresetStore.selected()?.ssid ?? "-"
        ]))
        zeehoCardTitleLabel?.text = "\(outputMode.title)仪表连接"
    }

    /// 连接失败时汇总“能查到的信息”，写日志并用小字显示在极核卡片里。
    private func zeehoFailureSummary(_ raw: String) -> String {
        let local = ReceiverConfiguration.wifiIPv4Address() ?? "-"
        let target = usesAutomaticZeehoAddress
            ? CWL("自动查找")
            : (activeZeehoAddressField.text?.isEmpty == false ? activeZeehoAddressField.text! : "-")
        let ssid = WiFiPresetStore.selected()?.ssid ?? "-"
        var ports: [String] = []
        for port in ["10930", "10922", "10711", "10710"] where raw.contains(port) { ports.append(port) }
        let portText = ports.isEmpty ? CWL("端口未知") : CWL("涉及端口") + " " + ports.joined(separator: "/")
        return CWL("本机 {1} → 仪表 {2}（Wi-Fi：{3}）· {4} · 原始错误：{5}",
                   [local, target, ssid, portText, raw])
    }

    /// 从日志里识别仪表型号与分辨率，并给出选择提示。
    /// 具体车型：不自动换车型（用户选了什么就用什么），只在分辨率不符时提示一次；
    /// 投屏真的断了（会话关闭/超时）→ 自动重连，最多 3 次。
    private func handleZeehoFailure(_ message: String) {
        // 任何极核失败都先把最近的协议收发落盘，便于事后分析。
        _ = ProtocolTrace.shared.saveOnFailure(CWL("极核失败：") + message)
        // 测试投屏：识别阶段失败就换下一组；轮测阶段只记录当前次，由流程推进。
        if zeehoTestRunning {
            switch zeehoTestPhase {
            case .identifying:
                finishZeehoIdentificationAttempt(failure: message)
            case .rounds:
                if zeehoTestGroupIndex != nil { finishZeehoRoundAttempt(failure: message) }
            case .idle:
                break
            }
            return
        }
        // 全系自适应：协商失败就换下一组，不自动重连也不自动换车型。
        if outputMode == .zeehoAdaptive {
            advanceZeehoAdaptiveCombo()
            return
        }
        let isMismatch = message.contains(CWL("配置不符")) || message.contains(CWL("媒体尺寸")) || message.contains(CWL("不支持尺寸"))
        guard isMismatch else {
            scheduleAutoReconnect()
            return
        }
        // 具体车型不自动换车型：只提示一次，由用户自己决定要不要换。
        guard !mismatchFixAttempted else { return }
        mismatchFixAttempted = true
        let sizeText = Self.parseSize(from: message).map { "（仪表上报 \($0)）" } ?? ""
        log(CWL("仪表分辨率与当前车型不匹配{1}，按你选的车型继续，不自动切换。需要的话请在「输出设置 → 车型选择」里手动换型号或选「全系自适应」。", [sizeText]))
    }

    /// 从错误文本里解析分辨率，如 “2048×968”。
    private static func parseSize(from text: String) -> String? {
        guard let range = text.range(of: "\\d{3,4}[×xX]\\d{3,4}", options: .regularExpression) else { return nil }
        return String(text[range]).replacingOccurrences(of: "x", with: "×")
            .replacingOccurrences(of: "X", with: "×")
    }

    /// 硬件标识（如 iPhone14,5），用于区分同系统的不同机型。
    private static func hardwareIdentifier() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    /// App 当前常驻内存（MB）。
    private static func residentMB() -> Int {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.resident_size / 1_048_576) : -1
    }

    /// 系统给本进程剩余的可用内存（MB）。
    private static func availableMB() -> Int {
        let bytes = os_proc_available_memory()
        return bytes > 0 ? bytes / 1_048_576 : -1
    }

    /// 不再用分辨率反推车型；车型只认 HUName/HUID 或用户手动选择。
    private static func model(for sizeText: String) -> HeadUnitOutput? {
        nil
    }

    /// 仪表断开后自动“停止 + 重新启动”，省掉手动两步；连续 5 次失败就收手并给提示。
    private func scheduleAutoReconnect() {
        // 官方自带「自动重启」开关时交给它，避免两套重启互相触发。
        guard !autoRestartSwitch.isOn else { return }
        // 同一次点击内的连接重试由 castAutoRetryTask 负责（0.6 秒一次、共 3 次），
        // 这里再排一次 1.5 秒的重启会把它打断。
        guard castAutoRetryAttempts == 0, castAutoRetryTask == nil else { return }
        guard running, outputMode.zeehoProfile != nil, !autoReconnectScheduled else { return }
        // 与春风一致：退避 1.5 / 3 / 5 秒，3 分钟窗口内一直重试；超出窗口才停下。
        let now = Date()
        if let since = autoReconnectSince, now.timeIntervalSince(since) >= 180 {
            autoReconnectScheduled = false
            let text = CWL("已连续 3 分钟无法连接仪表，先停在这里。请检查：手机是否还连着仪表 Wi-Fi、仪表是否已打开投屏；确认后点「启动本机 CarPlay」即可。")
            log(text)
            updateZeehoStatus(text)
            return
        }
        if autoReconnectSince == nil { autoReconnectSince = now }
        autoReconnectScheduled = true
        autoReconnectAttempts += 1
        let attempt = autoReconnectAttempts
        let delays: [Double] = [1.5, 3.0, 5.0]
        let delay = delays[min(attempt - 1, delays.count - 1)]
        log(CWL("仪表连接中断，{1} 秒后自动重连（第 {2} 次）", [String(format: "%.1f", delay), String(attempt)]))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.autoReconnectScheduled = false
            guard self.running, self.castAutoRetryAttempts == 0 else { return }
            self.stop()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, !self.running, self.castAutoRetryAttempts == 0 else { return }
                self.restartingAutomatically = true
                self.toggleReceiver()
                self.restartingAutomatically = false
            }
        }
    }

    @discardableResult
    private func saveLogFile() -> URL? {
        guard !lines.isEmpty else { return nil }
        let manager = FileManager.default
        guard let documents = manager.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        if let existing = try? manager.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil) {
            for url in existing where url.lastPathComponent.hasPrefix("CarWithin-日志") && url.pathExtension == "txt" {
                try? manager.removeItem(at: url)
            }
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-"
        let url = documents.appendingPathComponent("CarWithin-日志-\(ver)-\(formatter.string(from: Date())).txt")
        do {
            try logExportText.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            log(CWL("日志保存失败：{1}", [String(describing: error.localizedDescription)]))
            return nil
        }
    }

    private func detectMeterInfo(_ message: String) {
        var changed = false
        var reportedName: String?
        var reportedSizeText: String?
        if let range = message.range(of: "HUName=\"") {
            let rest = message[range.upperBound...]
            if let end = rest.firstIndex(of: "\"") {
                let name = String(rest[..<end])
                reportedName = name
                if name != meterName { meterName = name; changed = true }
                // 记住上一次的 HUName：下次启动前就能按车型锁定尺寸（AE8 / AE4 Pro 等）。
                UserDefaults.standard.set(name, forKey: "zeehoLastMeterHUName")
                if message.contains(CWL("测试仪表")) { meterIsTestFixture = true }
            }
        }
        if let range = message.range(of: CWL("仪表报告 ")) {
            let rest = String(message[range.upperBound...])
            // 日志是「仪表报告 2048×968，回应 H.264 / 2048×968」，按空格切会把「，回应」吞进去；
            // 用正则只取分辨率本身。
            if let text = Self.parseSize(from: rest) {
                reportedSizeText = text
                if text != meterSizeText {
                    meterSizeText = text
                    changed = true
                    Self.rememberReportedSize(text, huName: meterName)
                    log(CWL("[SCREEN] 上报={1} 输出={2} 车型={3} HUName={4}",
                            [text, zeehoSourcePreset?.description ?? "-",
                             zeehoDisplayModel ?? recognizedZeehoModel ?? "-",
                             meterName ?? "-"]))
                    if let model = zeehoDisplayModel ?? recognizedZeehoModel,
                       Self.yearVariantSize(forModel: model) != nil {
                        log(CWL("年份款命中：{1}", [model]))
                    }
                    if testingCasting {
                        log(CWL("测试投屏：仪表上报 {1}", [text]))
                    }
                    refreshModelMismatchHint()
                    autoMatchAdaptiveSourceSize(text)
                    if text == "2048×968", outputMode.zeehoProfile != nil, outputMode != .zeehoAE4i, outputMode != .zeehoAdaptive, !running {
                        log(CWL("检测到仪表上报 2048×968，建议在「输出设置 → 车型选择」里选择「极核 AE4i Pro+ 6.2 寸」。"))
                    }
                }
            }
        }
        if zeehoTestRunning {
            zeehoTestNoteMeterData(huName: reportedName, sizeText: reportedSizeText)
        }
        if changed {
            if running { startAE6MemoryMonitorIfNeeded() }
            reloadVisibleSettings()
            // 合并成一行，方便用户直接复制反馈「HUName + 上报尺寸 + 识别结果」。
            if let name = meterName, let size = meterSizeText {
                log(CWL("仪表：HUName={1} · 上报 {2} · 识别为 {3}",
                        [name, size, recognizedZeehoModel ?? CWL("未知型号")]))
            }
        }
    }

    /// 测试投屏：只认本次日志里真实出现的 HUName/尺寸，避免拿上一轮的旧值锁定。
    private func zeehoTestNoteMeterData(huName: String?, sizeText: String?) {
        guard zeehoTestRunning else { return }
        if let huName, zeehoTestPhase == .identifying {
            zeehoTestCurrentHUName = huName
            zeehoTestConnected = true
        }
        if let sizeText, let size = Self.parseFrameSize(sizeText) {
            zeehoTestConnected = true
            if zeehoTestPhase == .identifying {
                zeehoTestCurrentSize = size
            } else if zeehoTestPhase == .rounds {
                zeehoTestReportedSizeText = sizeText
                if let locked = zeehoTestLockedSize, size != locked {
                    zeehoTestMismatch = true
                }
            }
        }
        if zeehoTestPhase == .identifying { maybeLockZeehoTestIdentification() }
    }

    /// 全系/一代/二代/AE5i Pro：仪表上报尺寸后，自动把源画布匹配成上报尺寸（1:1），必要时重启一次。
    private func autoMatchAdaptiveSourceSize(_ sizeText: String) {
        // 1.6.1：诊断降档期间锁死尺寸——否则重连后仪表一上报就被改回原尺寸，降档等于白做。
        guard zeehoForcedSourceSize == nil else { return }
        // 测试投屏：测试画面由输出栈按仪表上报尺寸直接渲染，不需要（也不能）重启整个 CarPlay。
        guard !testingCasting, !zeehoTestRunning, zeehoTestGroupIndex == nil else { return }
        let adaptive = outputMode == .zeehoAdaptive || outputMode == .zeeho || outputMode == .zeehoAE4i || outputMode == .zeehoAE5iPro || outputMode == .zeehoAE4Pro || outputMode == .zeehoAE8 || outputMode == .zeehoAE6 || outputMode == .zeehoAE2
        guard adaptive, !zeehoAdaptiveAutoMatched, let reported = Self.parseFrameSize(sizeText) else { return }
        zeehoAdaptiveAutoMatched = true
        // 一代屏走旧协议栈：只有 1024 宽以内的老屏才强制 1024；2048×968 这类按上报尺寸走。
        let target: InstrumentFrameSize
        if outputMode == .zeeho, reported.width <= 1024 {
            target = InstrumentFrameSize(width: 1024, height: reported.height)
        } else {
            target = carPlaySourceSize(reported)
        }
        let current = zeehoAdaptiveSourceSize ?? outputMode.zeehoProfile?.preferredSize
        guard target != current else { return }
        zeehoAdaptiveSourceSize = target
        rememberSizeForCurrentHUName(target)
        // iOS 16 的 CarPlay 在启动后 1 秒内被 stop/start 一次就再也回连不上（10:27:25 的日志就是这样）；
        // 当前输出栈已经按仪表上报尺寸编码，直接缩放即可，不需要为“源画布 1:1”重启整个 CarPlay。
        log(CWL("自适应源画布记录为 {1}；当前 CarPlay 会话保持不动，下次启动再用新尺寸", [target.description]))
        // 不调用 stop()/toggleReceiver()：保持 CarPlay 控制连接和 PXC 会话。
    }

    private func updateZeehoStats(fps: Double, bitrate: Int) {
        currentZeehoFPS = fps
        currentZeehoBitrateBps = bitrate
        if diagnosticSessionActive {
            let size = zeehoSourcePreset ?? InstrumentFrameSize(width: 0, height: 0)
            let row = "\(ISO8601DateFormatter().string(from: Date())),\(String(format: "%.1f", fps)),\(String(format: "%.2f", Double(bitrate) / 1_000_000)),\(size.width),\(size.height)"
            diagnosticStatsLines.append(row)
            if diagnosticStatsLines.count > 60 {
                diagnosticStatsLines.removeFirst(diagnosticStatsLines.count - 60)
            }
        }
        let target = activeZeehoFrameRate.rawValue
        let bitrateChoice: String
        if outputMode == .zeehoAE4i || outputMode == .zeehoAE4Max25 || outputMode == .zeehoAdaptive || outputMode == .zeehoAE5iPro || outputMode == .zeehoAE4Pro || outputMode == .zeehoAE8 || outputMode == .zeehoAE6 {
            let option = selectedZeehoAE4iBitrate
            bitrateChoice = option == .auto ? CWL("自动") : "\(option.rawValue) Mbit/s"
        } else {
            bitrateChoice = CWL("自动")
        }
        let profile = (outputMode == .zeehoAE4i || outputMode == .zeehoAE4Max25 || outputMode == .zeehoAdaptive || outputMode == .zeehoAE5iPro || outputMode == .zeehoAE4Pro || outputMode == .zeehoAE8 || outputMode == .zeehoAE6) && selectedZeehoAE4iEncodeProfile == .main ? "Main" : "Baseline"
        let meter = [meterName, meterSizeText].compactMap { $0 }.joined(separator: " · ")
        let meterText = meter.isEmpty ? "" : meter + (recognizedZeehoModel.map { " · 识别：" + $0 } ?? "")
        let stats = String(format: CWL("帧率 %.1f/%d · 码率 %.1f/%@ · 编码 %@"),
                           fps, target, Double(bitrate) / 1_000_000, bitrateChoice, profile)
        zeehoStatsLabel.text = meterText.isEmpty ? stats : meterText + " · " + stats
        zeehoStatsLabel.isHidden = false
    }

    /// 按 HUName + 上报尺寸识别车型（只显示，不自动切）。
    private var recognizedZeehoModel: String? {
        guard let name = meterName else { return nil }
        if name.hasPrefix("CFDL29-F200") { return CWL("极核 AE4i Pro+") }
        if name.hasPrefix("CFDL29-FE4V") { return CWL("极核 AE3 Pro") }
        if name.hasPrefix("CFDL29-FB71") { return CWL("极核 AE6") }
        if name.hasPrefix("ZEEHO-220500") { return CWL("极核 AE8") }
        if name.hasPrefix("ZEEHO-1953e4") { return CWL("极核 AE4 Pro（2025）") }
        // 分辨率不参与车型识别；未收录的 HUName 统一按未知型号处理。
        return nil
    }

    // MARK: 预览门控：外部输出连上仪表后才显示画面

    private func prepareOutputGate() {
        awaitingOutputConnection = waitsForExternalOutput
        outputConnected = false
        // 只有用户手动启动时才清零重连计数；自动重连重启时保留计数，
        // 否则“最多 3 次”永远触发不了，会无限重连。
        if !restartingAutomatically {
            autoReconnectAttempts = 0; autoReconnectSince = nil
            didTryJPEGFallback = false
            castJPEGFallbackPending = false
            castAutoRetryAttempts = 0
            castAutoRetryTask?.cancel(); castAutoRetryTask = nil
            castAttemptSummary = nil
        }
        mismatchFixAttempted = false
        if !restartingAutomatically {
            displayedVideo = false
            videoSurface.isHidden = true
        }
        if waitsForExternalOutput, !testingCasting, !zeehoTestRunning {
            beginCastConnect()
        }
        refreshInlinePreview()
    }

    private var rememberedInstrumentWiFi: InstrumentWiFiMemory? {
        guard let data = UserDefaults.standard.data(forKey: "wifiFastHandoff.instrument.v1"),
              let memory = try? JSONDecoder().decode(InstrumentWiFiMemory.self, from: data),
              let gatewayPrefix = WiFiFastHandoffPolicy.subnetPrefix(of: memory.gateway),
              gatewayPrefix == memory.prefix else { return nil }
        return memory
    }

    private func rememberInstrumentWiFiConnected() {
        guard let local = ReceiverConfiguration.wifiIPv4Address(),
              let prefix = WiFiFastHandoffPolicy.subnetPrefix(of: local),
              let gateway = instrumentTargetIP(local: local),
              WiFiFastHandoffPolicy.subnetPrefix(of: gateway) == prefix else { return }
        let ssid = (WiFiPresetStore.selected()?.ssid ?? ssidField.text ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ssid.isEmpty else { return }
        let memory = InstrumentWiFiMemory(ssid: ssid, prefix: prefix, gateway: gateway)
        if let data = try? JSONEncoder().encode(memory) {
            UserDefaults.standard.set(data, forKey: "wifiFastHandoff.instrument.v1")
            log(CWL("[WIFI-FAST] 已记住仪表网络 {1} / {2}.x / 网关 {3}", [ssid, prefix, gateway]))
        }
        if fastHandoffToken != nil {
            log(CWL("[WIFI-FAST] 快速切网后仪表验真通过，取消一键加入兜底"))
            cancelFastHandoffFallback()
        }
    }

    private func cancelFastHandoffFallback() {
        fastHandoffFallbackTask?.cancel()
        fastHandoffFallbackTask = nil
        fastHandoffToken = nil
    }

    /// 1.6.25：仅在有历史成功记录、当前地址不在该仪表网段、且已保存匹配热点和凭据时，
    /// 跳过对当前家庭网关的无效 10930 验真，直接发携带仪表热点的启动请求让 iOS 切网。
    private func startFastInstrumentHandoffIfEligible() -> Bool {
        guard !performingAutoStart, !autoReconnectStarting, !restartingAutomatically,
              !diagnosticSessionActive, !testingCasting, !zeehoTestRunning,
              outputMode.zeehoProfile != nil,
              let memory = rememberedInstrumentWiFi,
              let selected = WiFiPresetStore.selected() else { return false }
        let password = (try? WiFiCredentials.password(for: selected.ssid)) ?? passwordField.text ?? ""
        let hasCredential = selected.isOpen || !password.isEmpty
        let local = ReceiverConfiguration.wifiIPv4Address()
        guard WiFiFastHandoffPolicy.shouldSkipPreflight(
            currentLocal: local, currentSSID: currentWiFiName, selectedSSID: selected.ssid,
            hasCredential: hasCredential, remembered: memory) else { return false }

        castPreflightTimer?.invalidate()
        castPreflightTimer = nil
        castPreflightInFlight = false
        castPreflightStartedAt = nil
        castPreflightProbeRunning = false
        castPreflightPassed = true
        castPhase = .connecting
        log(CWL("[WIFI-FAST] 当前本机 {1} 不在上次仪表网段 {2}.x，跳过家庭网关验真；直接发 CarPlay 启动请求触发切换",
                [local ?? "-", memory.prefix]))
        statusLabel.text = CWL("正在切换到仪表热点…")
        refreshHomeHeaderAndButtons()
        refreshInlinePreview()

        cancelFastHandoffFallback()
        let token = UUID()
        fastHandoffToken = token
        let fallbackPassword = selected.isOpen ? "" : password
        let work = DispatchWorkItem { [weak self] in
            self?.runFastHandoffFallback(token: token, memory: memory,
                                         ssid: selected.ssid, password: fallbackPassword)
        }
        fastHandoffFallbackTask = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
        toggleReceiver()
        return true
    }

    private func runFastHandoffFallback(token: UUID, memory: InstrumentWiFiMemory,
                                        ssid: String, password: String) {
        guard fastHandoffToken == token else { return }
        fastHandoffFallbackTask = nil
        let current = ReceiverConfiguration.wifiIPv4Address()
        if WiFiFastHandoffPolicy.isOnRememberedInstrument(currentLocal: current, remembered: memory) {
            log(CWL("[WIFI-FAST] 8 秒检查时已在仪表网段 {1}.x，不调用一键加入", [memory.prefix]))
            return
        }
        guard running || castPreflightInFlight || waitingForNetwork else {
            log(CWL("[WIFI-FAST] 8 秒检查时启动流程已结束且未切网，不调用一键加入"))
            return
        }
        log(CWL("[WIFI-FAST] 8 秒仍未切到仪表网段 {1}.x（当前 {2}），调用系统一键加入兜底：{3}",
                [memory.prefix, current ?? "-", ssid]))
        statusLabel.text = CWL("8 秒未自动切到仪表热点，正在请求系统加入 {1}…", [ssid])
        let credentials = WiFiJoin.Credentials(ssid: ssid, password: password)
        Task { @MainActor [weak self] in
            let (ok, message) = await WiFiJoin.join(credentials)
            guard let self, self.fastHandoffToken == token else { return }
            self.log(CWL("[WIFI-FAST] 一键加入兜底{1}：{2}",
                         [ok ? CWL("返回成功") : CWL("失败"), message]))
            self.statusLabel.text = ok
                ? CWL("系统已接受加入请求，等待仪表热点地址并继续…")
                : CWL("自动切换未完成，请在系统设置手动连接仪表热点后重试")
        }
    }

    private func beginWiFiPreflight() {
        if startFastInstrumentHandoffIfEligible() { return }
        castPreflightInFlight = true
        castPreflightStartedAt = Date()
        noteCastFlow(castFlow.start(reason: CWL("开始启动")))
        castPhase = .connecting
        statusLabel.text = CWL("正在连接仪表 Wi-Fi…")
        refreshHomeHeaderAndButtons()
        log(CWL("启动前等待仪表 Wi-Fi 稳定"))
        castPreflightTimer?.invalidate()
        let check: (Timer) -> Void = { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.updateCurrentWiFiName()
            self.refreshNetworkAddresses()
            let localOK = ReceiverConfiguration.wifiIPv4Address() != nil
            let elapsed = self.castPreflightStartedAt.map { Date().timeIntervalSince($0) } ?? 0
            // 不再用 SSID 名称做放行条件：iOS 部分系统/权限下 currentWiFiName 不可靠。
            // 有 IP 也不代表是仪表网络：再用 10930 探测验真，避免在别的 Wi-Fi 上白启 CarPlay。
            if localOK, elapsed >= 2.0, !self.castPreflightProbeRunning {
                timer.invalidate()
                self.castPreflightTimer = nil
                self.log(CWL("已拿到 Wi-Fi 地址，探测 10930 验真仪表网络…"))
                self.castPreflightProbeTries = 0
                self.runPreflightProbe()
            } else if !localOK, elapsed >= (self.wifiSSIDLooksInstrument ? 8.0 : 1.2) {
                timer.invalidate()
                self.castPreflightTimer = nil
                self.castPreflightInFlight = false
                self.castPreflightStartedAt = nil
                self.castPhase = .failed(CWL("仪表 Wi-Fi 未连接"))
                self.statusLabel.text = CWL("仪表连接失败：仪表 Wi-Fi 未连接")
                self.log(CWL("仪表连接失败：当前没有仪表 Wi-Fi 的 IPv4 地址"))
                if self.autoReconnectStarting {
                    self.autoReconnectStarting = false
                    self.log(CWL("[RC] 启动前 Wi-Fi 未就绪，3 秒后再试"))
                    self.scheduleAutoReconnectRetry(after: 3)
                }
                self.refreshHomeHeaderAndButtons()
                self.refreshInlinePreview()
            }
        }
        castPreflightTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true, block: check)
        RunLoop.main.add(castPreflightTimer!, forMode: .common)
        check(castPreflightTimer!)
    }

    /// 预检探测：失败自动重试 2 次（共 3 次），仍失败才严格拦住。
    private func runPreflightProbe() {
        guard castPreflightInFlight, !castPreflightProbeRunning else { return }
        castPreflightProbeRunning = true
        verifyInstrumentNetwork { [weak self] ok in
            guard let self else { return }
            self.castPreflightProbeRunning = false
            guard self.castPreflightInFlight else { return }
            if ok {
                self.castPreflightInFlight = false
                self.castPreflightStartedAt = nil
                self.instrumentWiFiProbeOK = true
                self.instrumentWiFiProbeSettled = true
                self.castPreflightPassed = true
                self.rememberInstrumentWiFiConnected()
                noteCastFlow(self.castFlow.preflightPassed(reason: CWL("预检通过")))
                self.log(CWL("仪表 Wi-Fi 验真通过，开始启动"))
                self.toggleReceiver()
                return
            }
            self.castPreflightProbeTries += 1
            if self.castPreflightProbeTries < 3 {
                self.log(CWL("仪表 Wi-Fi 验真未通过，重试 {1}/2", [String(self.castPreflightProbeTries)]))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    self?.runPreflightProbe()
                }
                return
            }
            self.castPreflightInFlight = false
            self.castPreflightStartedAt = nil
            self.instrumentWiFiProbeOK = false
            self.instrumentWiFiProbeSettled = true
            let target = ReceiverConfiguration.wifiIPv4Address().flatMap { self.instrumentTargetIP(local: $0) } ?? "?"
            self.castPhase = .failed(CWL("仪表投屏端口未打开"))
            noteCastFlow(self.castFlow.preflightFailed(reason: CWL("预检失败"), retryLeft: false))
            self.statusLabel.text = CWL("仪表 10930 无应答：先在极核官方 App 打开「投屏导航」，再划掉重试")
            self.log(CWL("仪表 10930 验真失败：探测 {1} 无应答（Wi-Fi 已连接，不是网段问题）", [target]))
            // 1.5.69：10930 不可靠（AE8 MY25 实测 PXC 仍能握手），自动跳过验真继续试一次。
            if !self.autoReconnectStarting, !self.didAutoSkip10930 {
                self.didAutoSkip10930 = true
                self.castPreflightPassed = true
                self.instrumentWiFiProbeOK = true
                self.instrumentWiFiProbeSettled = true
                self.log(CWL("[PREFLIGHT] 10930 无应答，自动跳过验真，继续尝试 PXC 启动"))
                self.toggleReceiver()
                return
            }
            if !self.autoReconnectStarting {
                let alert = UIAlertController(
                    title: CWL("仪表 10930 无应答"),
                    message: CWL("通常是仪表投屏端口还没打开。可以先去极核官方 App 打开「投屏导航」再划掉后重试；也可以仍然尝试启动。"),
                    preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
                alert.addAction(UIAlertAction(title: CWL("仍然尝试"), style: .default) { [weak self] _ in
                    guard let self else { return }
                    self.castPreflightPassed = true
                    self.instrumentWiFiProbeOK = true
                    self.instrumentWiFiProbeSettled = true
                    self.log(CWL("[PREFLIGHT] 用户选择跳过 10930 验真，直接尝试启动"))
                    self.toggleReceiver()
                })
                (self.settingsNavigation ?? self).present(alert, animated: true)
            }
            if self.autoReconnectStarting {
                self.autoReconnectStarting = false
                self.log(CWL("[RC] 启动前探测失败，5 秒后再试"))
                self.scheduleAutoReconnectRetry(after: 5)
            }
            self.refreshHomeHeaderAndButtons()
            self.refreshInlinePreview()
        }
    }

    private func cancelWiFiPreflight() {
        cancelFastHandoffFallback()
        castPreflightTimer?.invalidate()
        castPreflightTimer = nil
        castPreflightInFlight = false
        castPreflightProbeRunning = false
        castPreflightPassed = false
        castPreflightStartedAt = nil
        castPhase = .idle
        statusLabel.text = CWL("未启动")
        refreshHomeHeaderAndButtons()
        refreshInlinePreview()
    }

    private var needsBluetoothForCasting: Bool {
        AutoStartPolicy.shared.backgroundWakeEnabled
            || (AutoStartPolicy.shared.masterEnabled && AutoStartPolicy.shared.requirement == .wifiAndBluetooth)
    }

    private func beginCastConnect() {
        let startIPv4 = ReceiverConfiguration.wifiIPv4Address()
        castStartIPv4 = startIPv4
        if let startIPv4, castFlow.phase == .idle || castFlow.phase == .failed || castFlow.phase == .waiting {
            noteCastFlow(castFlow.start(reason: CWL("直接启动")))
            noteCastFlow(castFlow.preflightPassed(reason: CWL("直接启动")))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.running, let startIPv4 else { return }
            let now = ReceiverConfiguration.wifiIPv4Address()
            guard let now, now != startIPv4 else { return }
            self.log(CWL("[WIFI] 启动后本机 IP 从 {1} 变为 {2}，中止本轮用新地址重连", [startIPv4, now]))
            self.stop()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, !self.running else { return }
                self.toggleReceiver()
            }
        }
        castPreflightPassed = false
        castTimeoutTask?.cancel()
        castStartedAt = Date()
        castPhase = .connecting
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.running, !self.outputConnected else { return }
            if let started = self.castStartedAt, Date().timeIntervalSince(started) < 44 { return }
            self.log(CWL("仪表连接失败：45 秒内未出画面"))
            self.markCastFailed(CWL("仪表连接失败：45 秒内未出画面，请确认仪表已亮屏并打开投屏"))
        }
        castTimeoutTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 45, execute: task)
        // 5 秒“没有媒体配置”看门狗已移除：1.5.7 起由 ZeehoOutput 在内部只重连 PXC
        // （最多 3 次、每次 2 秒判定），这里再判失败会把它打断。兜底交给上面的 30 秒任务。
        handshakeWatchdog?.cancel()
        handshakeWatchdog = nil
    }

    private func markCastConnected() {
        castTimeoutTask?.cancel()
        castTimeoutTask = nil
        handshakeWatchdog?.cancel()
        handshakeWatchdog = nil
        castAutoRetryTask?.cancel()
        castAutoRetryTask = nil
        castStartedAt = nil
        castPhase = .streaming
        if castAutoRetryAttempts > 0 {
            log(CWL("第 {1} 次连接成功（前 {2} 次没有回媒体配置）",
                    [String(castAutoRetryAttempts + 1), String(castAutoRetryAttempts)]))
        }
        castAutoRetryAttempts = 0
        castJPEGFallbackPending = false
        didTryJPEGFallback = false
        refreshHomeHeaderAndButtons()
        refreshInlinePreview()
    }

    private func markCastFailed(_ message: String) {
        guard running else { return }
        StructuredEventLog.shared.exportIncident(message)
        // 已经排好自动重连时，忽略迟到的重复失败通知，避免把重连任务自己取消掉。
        guard castAutoRetryTask == nil else { return }
        switch castPhase {
        case .connecting, .streaming: break
        case .idle, .failed: return
        }
        castTimeoutTask?.cancel()
        castTimeoutTask = nil
        handshakeWatchdog?.cancel()
        handshakeWatchdog = nil
        castStartedAt = nil
        castPhase = .failed(message)
        outputConnected = false
        displayedVideo = false
        videoSurface.isHidden = true
        statusLabel.text = message
        updateZeehoStatus(message)
        log(message)
        let wasAutoReconnect = autoReconnectStarting
        if running || waitingForNetwork { stop() }
        if wasAutoReconnect {
            autoReconnectStarting = false
            autoReconnectWaiting = true
            log(CWL("[RC] 第 {1}/3 次启动失败，5 秒后再试", [String(autoReconnectAttempt)]))
            statusLabel.text = CWL("信号源丢失，正在重新连接仪表…")
            scheduleAutoReconnectRetry(after: 5)
            refreshHomeHeaderAndButtons()
            refreshInlinePreview()
            return
        }
        let isAE8 = zeehoDisplayModel?.contains("AE8") == true || recognizedZeehoModel?.contains("AE8") == true
        // 1.5.71：AE8 备用通道默认开启（10711 失败自动切 EasyConn 直连）；仍可在实验区关掉。
        let ae8FallbackEnabled = UserDefaults.standard.object(forKey: "ae8FallbackChannel") as? Bool ?? true
        if isAE8, ae8FallbackEnabled, !ae8FallbackActive, !testingCasting, !zeehoTestRunning {
            ae8FallbackActive = true
            log(CWL("[AE8-5] AE8 常规通道失败（10711 超时），切备用通道重试"))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, !self.running else { return }
                self.castPhase = .idle
                self.toggleReceiver()
            }
        } else if isAE8, !zeehoAE8Use720, !testingCasting, !zeehoTestRunning {
            zeehoAE8Use720 = true
            log(CWL("AE8 676 失败，改用 1280×720 源画面重试一次"))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, !self.running else { return }
                self.castPhase = .idle
                self.toggleReceiver()
            }
        } else if shouldAutoRetryCast(message) {
            // 关键：极核仪表经常第一次不回 10711、重连一次就好。
            // 以前一次点击只连一次，失败就等 20 秒收摊；现在同一次点击内自动重连。
            scheduleCastAutoRetry()
        } else if castAutoRetryAttempts > 0 {
            log(CWL("连续 {1} 次没有回媒体配置，已停止自动重连", [String(castAutoRetryAttempts + 1)]))
        }
        refreshHomeHeaderAndButtons()
        refreshInlinePreview()
    }

    /// 本次失败是否值得在同一次点击里自动重连。
    private func shouldAutoRetryCast(_ message: String) -> Bool {
        guard !testingCasting, !zeehoTestRunning, zeehoTestGroupIndex == nil else { return false }
        guard outputMode.zeehoProfile != nil else { return false }
        // ZeehoOutput 已经在内部只重连 PXC 3 次了；再整段重启会变成 6~9 次，太吵。
        if message.contains(CWL("已自动重连")) { return false }
        // 「兼容自适应」自己会逐组切换协议栈，别和这里的重连抢。
        if outputMode == .zeehoAdaptive, zeehoStartMode == .adaptive { return false }
        // 尺寸/车型不匹配重连也不会变好，交给用户换车型。
        if message.contains(CWL("配置不符")) || message.contains(CWL("媒体尺寸")) { return false }
        return castAutoRetryAttempts + 1 < Self.castAutoRetryLimit
    }

    /// 同一次点击内的自动重连：0.6 秒后整段重来，最多共 3 次。
    private func scheduleCastAutoRetry() {
        guard castAutoRetryTask == nil else { return }
        castAutoRetryAttempts += 1
        let attempt = castAutoRetryAttempts + 1
        // 最后一次尝试改用 JPEG 协商（只影响本次会话，不改用户设置）。
        if attempt >= Self.castAutoRetryLimit, !didTryJPEGFallback {
            didTryJPEGFallback = true
            castJPEGFallbackPending = true
        }
        let delay: TimeInterval = 0.6
        log(CWL("仪表没有回连媒体通道，{1} 秒后自动重连（第 {2}/{3} 次）",
                [String(format: "%.1f", delay), String(attempt), String(Self.castAutoRetryLimit)]))
        castPhase = .connecting
        let retryText = CWL("正在重连仪表（第 {1}/{2} 次）…", [String(attempt), String(Self.castAutoRetryLimit)])
        statusLabel.text = retryText
        updateZeehoStatus(retryText)
        refreshHomeHeaderAndButtons()
        refreshInlinePreview()
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.castAutoRetryTask = nil
            guard !self.running, !self.waitingForNetwork else { return }
            self.restartingAutomatically = true
            self.toggleReceiver()
            self.restartingAutomatically = false
        }
        castAutoRetryTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }

    /// 1.6.24：只对浏览器外部输出、本机模式、视频输出开启时的系统监听器失效做有限恢复。
    private func handleReceiverFailure(_ reason: NativeReceiver.Failure) {
        let now = ProcessInfo.processInfo.systemUptime
        listenerRetries.removeAll { now - $0 >= 60 }
        guard reason == .defunctListener, outputMode == .browser,
              modeControl.selectedSegmentIndex == 1, videoOutputSwitch.isOn,
              listenerRetries.count < 2 else {
            failExternalOutput(CWL("仪表没有响应"))
            return
        }
        listenerRetries.append(now)
        log(CWL("浏览器投屏监听失效，正在恢复连接（第 {1}/2 次）", [String(listenerRetries.count)]))
        restartCarPlay(reason: CWL("浏览器投屏监听失效，正在恢复连接"), preservingBackgroundAudio: true)
    }

    private func failExternalOutput(_ message: String) {
        if waitsForExternalOutput {
            markCastFailed(CWL("仪表连接失败：") + message)
        } else {
            stop()
            statusLabel.text = message
        }
    }

    /// 协商已通过却迟迟没有首帧：自动落盘抓包。全系自适应按 10 秒推进组合，其余车型走 JPEG 回退。
    private func scheduleNegotiationWatchdog() {
        // 组合测试由每组自己的 10 秒计时器推进，不用通用看门狗。
        guard !testingCasting, !zeehoTestRunning, zeehoTestGroupIndex == nil else { return }
        // 201：诊断自己管每一步的超时和重连节奏，看门狗不再插一脚（否则会和 8 秒间隔抢着重启）。
        guard !diagnosticSessionActive else { return }
        negotiationWatchdog?.cancel()
        let isAdaptive = outputMode == .zeehoAdaptive
        let timeout: TimeInterval = isAdaptive ? 10 : 12
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.running, !self.outputConnected else { return }
            let reason = CWL("媒体协商通过但 {1} 秒内没有首帧（车型 {2}）", [String(Int(timeout)), self.outputMode.title])
            self.log(CWL("已自动保存失败抓包：") + reason)
            _ = ProtocolTrace.shared.saveOnFailure(reason)
            _ = self.saveLogFile()
            if self.outputMode == .zeehoAdaptive, self.zeehoStartMode == .adaptive {
                self.advanceZeehoAdaptiveCombo()
            } else if self.outputMode == .zeehoAdaptive {
                self.stop()
                let alert = UIAlertController(title: CWL("车型启动失败"), message: CWL("没有出首帧，可改用兼容自适应重试。"), preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
                alert.addAction(UIAlertAction(title: CWL("改用兼容自适应"), style: .default) { [weak self] _ in
                    self?.selectZeehoMode(.adaptive, model: nil)
                    self?.toggleReceiver()
                })
                self.present(alert, animated: true)
            } else {
                self.retryWithJPEGIfPossible()
            }
        }
        negotiationWatchdog = item
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: item)
    }

    /// 全系自适应：当前组合没出首帧（或协商失败）就切下一组，每组等 10 秒。
    /// 全部失败则停住并提示，保留最后一份抓包。
    private func advanceZeehoAdaptiveCombo() {
        // 测试投屏由多组遍历统一推进（失败回调 / 每组计时器），不走这里。
        guard outputMode == .zeehoAdaptive, zeehoStartMode == .adaptive, !zeehoAdaptiveAdvancing,
              !testingCasting, !zeehoTestRunning, zeehoTestGroupIndex == nil else { return }
        let combos = ZeehoAdaptiveCombo.allCases
        let nextIndex = zeehoAdaptiveAttemptIndex + 1
        guard nextIndex < combos.count else {
            zeehoAdaptiveAttemptIndex = 0
            let text = CWL("全系自适应：{1} 组组合（{2}）都没出首帧，该仪表不在已知组合内。已保留最后一份抓包，可在「关于」里查看。",
                           [String(combos.count), combos.map(\.title).joined(separator: " / ")])
            log(text)
            updateZeehoStatus(CWL("该仪表不在已知组合内"))
            stop()
            return
        }
        zeehoAdaptiveAdvancing = true
        zeehoAdaptiveAttemptIndex = nextIndex
        let combo = combos[nextIndex]
        log(CWL("全系自适应：第 {1}/{2} 组未出首帧，改用「{3}」重试",
                [String(nextIndex + 1), String(combos.count), combo.title]))
        stop()
        // 201：诊断里停投屏后至少等 8 秒再请求，给 iPhone 收上一次会话的时间；正常投屏保持 0.5 秒。
        let retryDelay: TimeInterval = diagnosticSessionActive ? 8.0 : 0.5
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay) { [weak self] in
            guard let self else { return }
            self.zeehoAdaptiveAdvancing = false
            guard self.outputMode == .zeehoAdaptive, !self.running else { return }
            self.restartingAutomatically = true
            self.toggleReceiver()
            self.restartingAutomatically = false
        }
    }

    private func savedZeehoAdaptiveComboIndex() -> Int? {
        let raw = UserDefaults.standard.object(forKey: Self.zeehoAdaptiveBestComboKey) as? Int
        guard let raw else { return nil }
        // 1.3.30：去掉与「旧协议 H.264」完全相同的「旧协议 JPEG」（旧 raw 3），老值映射回旧协议 H.264。
        if raw == 3 {
            UserDefaults.standard.set(ZeehoAdaptiveCombo.legacyH264.rawValue, forKey: Self.zeehoAdaptiveBestComboKey)
            return ZeehoAdaptiveCombo.legacyH264.rawValue
        }
        guard ZeehoAdaptiveCombo(rawValue: raw) != nil else { return nil }
        return raw
    }

    private func saveZeehoAdaptiveCombo() {
        let combos = ZeehoAdaptiveCombo.allCases
        guard combos.indices.contains(zeehoAdaptiveAttemptIndex) else { return }
        UserDefaults.standard.set(zeehoAdaptiveAttemptIndex, forKey: Self.zeehoAdaptiveBestComboKey)
        log(CWL("全系自适应：已记住「{1}」组合，下次直接用", [combos[zeehoAdaptiveAttemptIndex].title]))
    }

    /// 自适应：H.264 协商通过却没有首帧时，自动改用 JPEG 重试一次；
    /// JPEG 也不行就停住，避免来回跳。
    /// 注意：JPEG 只通过会话级 override 生效（castJPEGFallbackPending），不改用户的 H.264/JPEG 设置。
    private func retryWithJPEGIfPossible() {
        guard outputMode.zeehoProfile != nil else { return }
        guard !didTryJPEGFallback else {
            castJPEGFallbackPending = false
            log(CWL("JPEG 也没有出首帧，停止本次投屏。该仪表可能不属于极核 PXC 协议，或需要其它启动方式。"))
            stop()
            return
        }
        didTryJPEGFallback = true
        castJPEGFallbackPending = true
        log(CWL("H.264 没有出首帧，自动改用 JPEG 重试一次"))
        stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !self.running else { return }
            self.restartingAutomatically = true
            self.toggleReceiver()
            self.restartingAutomatically = false
        }
    }

    private func markOutputConnected() {
        negotiationWatchdog?.cancel()
        negotiationWatchdog = nil
        autoReconnectAttempts = 0
        hasCastedThisRun = true
        autoReconnectWaiting = false
        autoReconnectStarting = false
        autoReconnectAttempt = 0
        autoReconnectRetry?.cancel(); autoReconnectRetry = nil
        autoReconnectSettleTask?.cancel(); autoReconnectSettleTask = nil
        autoReconnectExhaustedLogged = false
        awaitingOutputConnection = false
        outputConnected = true
        noteCastFlow(castFlow.connected(reason: CWL("输出已连接")))
        startVehicleStatusPolling()
        startBLEDiagnostics()
        markCastConnected()
        refreshInlinePreview()
        refreshHomeHeaderAndButtons()
        if outputMode == .zeehoAdaptive, zeehoTestGroupIndex == nil, !zeehoTestRunning {
            saveZeehoAdaptiveCombo()
            zeehoAdaptiveAdvancing = false
        }
    }

    private func refreshInlinePreview() {
        let ready = !awaitingOutputConnection || outputConnected
        let home = showsUnifiedHome
        let testing = zeehoTestRunning || testingCasting
        let streaming: Bool
        switch castPhase {
        case .streaming: streaming = true
        default: streaming = false
        }
        let showVideo = displayedVideo && ready && (streaming || !waitsForExternalOutput)
        inlineVideoContainer.isHidden = home ? false : !showVideo
        videoSurface.isHidden = !showVideo
        // 1.5.83：出画面或测试图/诊断页覆盖时隐藏底图。
        idlePreviewImageView.isHidden = showVideo || testing
        homePreviewPlaceholder.isHidden = showVideo || testing
        switch castPhase {
        case .connecting:
            homePreviewPlaceholder.text = CWL("正在连接仪表画面…")
        case .failed:
            homePreviewPlaceholder.text = CWL("仪表连接失败")
        case .streaming:
            homePreviewPlaceholder.text = CWL("正在显示投屏画面…")
        case .idle:
            homePreviewPlaceholder.text = running ? CWL("正在连接仪表画面…") : CWL("等待启动投屏")
        }
        testPatternPreview.isHidden = !testing
        if showVideo { videoActions.isHidden = !ready } else { videoActions.isHidden = true }
    }

    private func startTestPatternPreview() {
        testPatternTimer?.invalidate()
        refreshTestPatternPreview()
        testPatternTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refreshTestPatternPreview()
        }
        RunLoop.main.add(testPatternTimer!, forMode: .common)
    }

    private func stopTestPatternPreview() {
        testPatternTimer?.invalidate()
        testPatternTimer = nil
        testPatternPreview.isHidden = true
    }

    private func refreshTestPatternPreview() {
        guard zeehoTestRunning || testingCasting else {
            stopTestPatternPreview()
            return
        }
        let fallback = zeehoSourcePreset
            ?? InstrumentFrameSize(width: 1024, height: 600)
        let full = zeehoTestLockedSize
            ?? meterSizeText.flatMap { text in
                let parts = text.split(separator: "×")
                guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else { return nil }
                return InstrumentFrameSize(width: w, height: h)
            }
            ?? fallback
        let width = 1024
        let height = max(2, Int(Double(full.height) * Double(width) / Double(max(1, full.width))) & ~1)
        let label: String
        var testFPS = 30
        if let index = zeehoTestGroupIndex, ZeehoAdaptiveCombo.allCases.indices.contains(index) {
            let combo = ZeehoAdaptiveCombo.allCases[index]
            testFPS = combo == .newH264 ? 30 : combo.usesLegacyStack ? 25 : 60
            label = zeehoTestPhase == .identifying
                ? CWL("识别 · {1}", [combo.title])
                : CWL("第 {1}/{2} 轮 · 第 {3}/{4} 组 · {5}", [
                    String(zeehoTestRound + 1), String(Self.zeehoTestRounds),
                    String(index + 1), String(ZeehoAdaptiveCombo.allCases.count), combo.title
                ])
        } else {
            label = CWL("识别中")
        }
        guard let buffer = testPatternCanvas.render(width: width, height: height,
                                                   fps: testFPS,
                                                   label: label,
                                                   sizeText: zeehoTestLockedSize?.description ?? meterSizeText ?? CWL("分辨率识别中")) else { return }
        let image = CIImage(cvPixelBuffer: buffer)
        guard let cg = testPatternContext.createCGImage(image, from: image.extent) else { return }
        testPatternPreview.image = UIImage(cgImage: cg)
        testPatternPreview.isHidden = false
    }

    // MARK: 日志导出与自动存档

    private var logExportText: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "-"
        let build = info["CFBundleVersion"] as? String ?? "-"
        let header = [
            "CarWithin \(version)（\(build)）日志",
            "导出时间：\(DateFormatter.localizedString(from: Date(), dateStyle: .medium, timeStyle: .medium))",
            "版本：\(version)（\(build)）",
            "车型：\(outputMode.title)",
            "系统：\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
        ]
        return header.joined(separator: "\n") + "\n\n" + lines.joined(separator: "\n")
    }

    @discardableResult
    private func configureConnectionCard(_ card: UIStackView, title: String, symbol: String, color: UIColor,
                                         instructions: String, status: UILabel,
                                         onTitle: ((UILabel) -> Void)? = nil) -> UILabel {
        configureOutputCard(card)
        let icon = UIImageView(image: UIImage(systemName: symbol))
        icon.tintColor = color
        icon.contentMode = .scaleAspectFit
        icon.widthAnchor.constraint(equalToConstant: 22).isActive = true
        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.adjustsFontForContentSizeCategory = true
        onTitle?(titleLabel)
        let header = UIStackView(arrangedSubviews: [icon, titleLabel])
        header.spacing = 8; header.alignment = .center
        let help = UILabel()
        help.text = instructions
        help.font = .preferredFont(forTextStyle: .subheadline)
        status.font = .preferredFont(forTextStyle: .footnote)
        status.textColor = .secondaryLabel
        for label in [help, status] {
            label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
        }
        card.addArrangedSubview(header)
        card.addArrangedSubview(help)
        card.addArrangedSubview(status)
        return help
    }

    private func refreshBrowserAddressLabels() {
        let unavailable = CWL("未连接 Wi-Fi")
        browserURLLabel.text = browserURL ?? (browserPort == nil ? CWL("HTTP 端口无效") : unavailable)
        browserCopyButton.isEnabled = browserURL != nil
        secureBrowserURLLabel.text = secureBrowserURL ?? (browserPortError == nil ? unavailable : CWL("请检查 HTTPS 端口"))
        secureBrowserCopyButton.isEnabled = secureBrowserURL != nil
    }

    private func refreshVideoOutputSummary() {
        videoOutputSwitch.isEnabled = !running && outputMode == .browser
        browserMapSwitch.isEnabled = !running
        videoOutputPortField.isEnabled = !running && outputMode == .browser && videoOutputSwitch.isOn
        secureVideoOutputPortField.isEnabled = videoOutputPortField.isEnabled
        if outputMode == .airPlay {
            videoOutputPortField.isEnabled = !running
            if !running {
                updateAirPlayStatus(browserPort == nil ? CWL("播放端口请输入 1–65535。") : CWL("等待启动 CarPlay。"))
            }
        }
        secureVideoOutputPortField.placeholder = String(defaultSecurePort)
        portStatus.text = browserPortError ?? (running ? CWL("停止 CarPlay 后可修改端口。") : CWL("启动 CarPlay 后即可打开上方地址。"))
        let showsLocalOutput = modeControl.selectedSegmentIndex != 2
        let isHome = showsLocalOutput
        title = isHome ? "" : "CarWithin"
        navigationItem.title = title
        navigationItem.rightBarButtonItem = isHome ? nil : settingsBarButton
        heroStack.isHidden = isHome
        homeHeaderRow.isHidden = !isHome
        homeStartRow.isHidden = !isHome
        homeActionRow.isHidden = !isHome
        homeUsageCard.isHidden = !isHome
        bugReportButton.isHidden = !isHome
        homeScroll.contentInset.bottom = isHome ? 84 : 0
        homeScroll.verticalScrollIndicatorInsets.bottom = isHome ? 84 : 0
        overviewContainer.isHidden = !isHome
        homePreviewCaption.isHidden = !isHome
        inlineVideoContainer.isHidden = !isHome && !displayedVideo
        homePreviewPlaceholder.isHidden = displayedVideo
        idlePreviewImageView.isHidden = displayedVideo
        zeehoCard.isHidden = true
        refreshOverview()
        if !running {
            let address = usesAutomaticZeehoAddress ? "自动查找仪表 IP" : "仪表 IP：\(activeZeehoAddressField.text ?? "192.168.0.1")"
            updateZeehoStatus("等待启动 CarPlay · \(address)")
        }
        ninebotCardInstructions?.text = ninebotInstructions
        ninebotCard.isHidden = isHome || !showsLocalOutput || outputMode.ninebotMode == nil
        if !running { updateNinebotStatus("等待启动 CarPlay · 仪表 IP：\(activeNinebotAddressField.text ?? "")") }
        motorcycleCard.isHidden = isHome || !showsLocalOutput || outputMode.motorcycleProfile == nil
        cfmotoCard.isHidden = isHome || !showsLocalOutput || !outputMode.cfmoto
        if !running {
            updateCfmotoStatus("等待启动 CarPlay · 仪表 IP：\(cfmotoAddressField.text?.isEmpty == false ? cfmotoAddressField.text! : "自动取网关")")
        }
        tailingCard.isHidden = isHome || !showsLocalOutput || outputMode != .tailing
        if !running { updateTailingStatus(CWL("等待启动 CarPlay · 仪表 IP：{1}", [String(describing: tailingAddressField.text ?? "192.168.1.1")])) }
        carLifeCard.isHidden = isHome || !showsLocalOutput || outputMode != .carLife
        airPlayCard.isHidden = isHome || !showsLocalOutput || outputMode != .airPlay
        browserCard.isHidden = isHome || outputMode != .browser || !videoOutputSwitch.isOn
        guard !isHome, outputMode == .browser, videoOutputSwitch.isOn else { return }
        refreshBrowserAddressLabels()
        secureBrowserDisclosure.configuration?.image = UIImage(systemName: httpsExpanded ? "chevron.up" : "chevron.down")
        secureBrowserDisclosure.accessibilityValue = httpsExpanded ? CWL("已展开") : CWL("已折叠")
        secureBrowserRow.isHidden = !httpsExpanded
        if !running {
            browserViewersLabel.text = CWL("启动后最多 {1} 台同时观看。", [String(describing: VideoOutputServer.maximumViewers)])
        }
    }
    @objc private func toggleHTTPSAddress() {
        UserDefaults.standard.set(!httpsExpanded, forKey: httpsExpandedKey)
        refreshVideoOutputSummary()
    }
    @objc private func copyVideoURL() { copy(browserURL, button: browserCopyButton) }
    @objc private func copySecureVideoURL() { copy(secureBrowserURL, button: secureBrowserCopyButton) }
    private func copy(_ url: String?, button: UIButton) {
        guard let url else { return }
        UIPasteboard.general.string = url
        button.setTitle(CWL("已复制"), for: .normal)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { button.setTitle(CWL("复制"), for: .normal) }
    }
    @objc private func startPictureInPicture() {
        if !pictureInPicture.start() { statusLabel.text = CWL("暂时无法开启画中画") }
    }
    private var displayAspectHeight: CGFloat {
        let plan = planDisplay(for: targetScreen)
        return CGFloat(plan.height) / CGFloat(plan.width)
    }
    private func configureDisplay(_ config: inout ReceiverConfiguration) {
        let screen = targetScreen
        let plan = planDisplay(for: screen)
        // 1.6.11 实验（默认关）：只影响 iOS 16 的本机 CarPlay，并且只改对时基准。
        config.usesLocalIOS16UptimeClock = modeControl.selectedSegmentIndex == 1
            && ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 16
            && UserDefaults.standard.bool(forKey: Self.localCarPlayIOS16UptimeKey)
        config.usesLocalIOS16OpeningRecovery = modeControl.selectedSegmentIndex == 1
            && ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 16
            && UserDefaults.standard.bool(forKey: Self.localCarPlayIOS16OpeningKey)
        config.rightHandDrive = driveControl.selectedSegmentIndex == 1
        config.width = plan.width; config.height = plan.height
        config.maxFPS = plan.fps; config.videoCodec = plan.codec
        config.widthPhysicalMM = plan.iconWidthMM
        config.browserPerformance = selectedPerformance
        config.showTouches = showTouchesSwitch.isOn
        if carButtonSwitch.isOn {
            config.oemIconPNG = customVehicleIcon ?? Self.carButtonIcon
            config.oemIconLabel = String((nameField.text ?? "").prefix(12)).isEmpty ? "CarWithin" : String((nameField.text ?? "").prefix(12))
        }
        let source = outputMode != .browser ? headUnitOutput.selectedTitle
            : followsCarScreen ? (screen.map { CWL("车机屏幕 {1}", [String(describing: $0.title)]) } ?? CWL("尚无车机屏幕，用固定分辨率")) : CWL("固定尺寸")
        log(CWL("画面计划：{1}×{2} @ {3} FPS {4}（{5}{6}）", [String(describing: plan.width), String(describing: plan.height), String(describing: plan.fps), String(describing: plan.codec.displayName), String(describing: source), String(describing: lightLevel > 0 ? CWL("，减轻档 {1}", [String(describing: lightLevel)]) : "")]))
        config.browserAudio = soundOutput == .browser && config.videoOutputPort != nil && outputMode == .browser
        config.externalMapEnabled = browserMapSwitch.isOn && (outputMode != .browser || config.videoOutputPort != nil)
        if outputMode == .airPlay, config.videoOutputPort != nil { config.airPlayStreamID = UUID() }
        if let profile = zeehoEffectiveProfile {
            if let testIndex = zeehoTestGroupIndex, ZeehoAdaptiveCombo.allCases.indices.contains(testIndex) {
                // 测试投屏：无论当前选的是哪一档，都按「第 N 组」切换协议栈与媒体格式。
                // 只改本次会话（zeehoJPEGSessionOverride），不写用户设置（见 BD）。
                let combo = ZeehoAdaptiveCombo.allCases[testIndex]
                config.zeehoProfile = combo.usesLegacyStack ? .zeeho62 : (zeehoEffectiveProfile == .zeehoAE8 ? .zeehoAE8 : combo.profile)
                ReceiverConfiguration.zeehoJPEGSessionOverride = combo.jpeg
                // 测试投屏：新协议 H.264 按 30 FPS / 15M，避免 60 FPS 在 AE4i 上直接失败；
                // 新协议 JPEG 仍按 60 FPS / 15M；旧协议固定 25 FPS。
                if zeehoTestPhase == .rounds, !combo.usesLegacyStack {
                    config.zeehoFrameRate = combo == .newH264 ? .fps30 : .fps60
                    config.zeehoBitrate = .m15
                } else {
                    config.zeehoFrameRate = selectedZeehoFrameRate
                    config.zeehoBitrate = selectedZeehoAE4iBitrate
                }
                activeZeehoFrameRate = config.zeehoFrameRate
                config.zeehoVideoMode = selectedZeehoVideoMode
                config.zeehoEncodeProfile = selectedZeehoAE4iEncodeProfile
            } else if outputMode == .zeehoAdaptive {
                // 已知车型直接走新协议 H.264，不再轮询自适应组合；仅自适应模式才试多组。
                let known = zeehoStartMode != .adaptive && effectiveZeehoPreset != nil
                let combo: ZeehoAdaptiveCombo = known ? .newH264
                    : (ZeehoAdaptiveCombo.allCases.indices.contains(zeehoAdaptiveAttemptIndex)
                        ? ZeehoAdaptiveCombo.allCases[zeehoAdaptiveAttemptIndex] : .newH264)
                config.zeehoProfile = known ? (zeehoEffectiveProfile ?? combo.profile) : combo.profile
                // 只改本次会话，不写用户设置（见 BD）。
                ReceiverConfiguration.zeehoJPEGSessionOverride = combo.jpeg
                config.zeehoFrameRate = selectedZeehoFrameRate
                activeZeehoFrameRate = config.zeehoFrameRate
                config.zeehoVideoMode = selectedZeehoVideoMode
                config.zeehoBitrate = selectedZeehoAE4iBitrate
                config.zeehoEncodeProfile = selectedZeehoAE4iEncodeProfile
            } else {
                config.zeehoProfile = profile
                config.zeehoFrameRate = selectedZeehoFrameRate
                activeZeehoFrameRate = config.zeehoFrameRate
                config.zeehoVideoMode = selectedZeehoVideoMode
                if outputMode == .zeehoAE4i || outputMode == .zeehoAE4Max25 || outputMode == .zeehoAE5iPro {
                    config.zeehoBitrate = selectedZeehoAE4iBitrate
                    config.zeehoEncodeProfile = selectedZeehoAE4iEncodeProfile
                } else if outputMode == .zeehoSEPlus {
                    config.zeehoBitrate = selectedZeehoSEPlusBitrate
                    config.zeehoEncodeProfile = selectedZeehoSEPlusEncodeProfile
                } else {
                    config.zeehoBitrate = .auto
                    config.zeehoEncodeProfile = .baseline
                }
            }
            // 1.5.87：故障排查内部临时切旧协议（旧 6.2 协议实现）——无用户开关，跑完自动恢复。
            if diagnosticForceLegacyStack, config.zeehoProfile != nil {
                config.zeehoProfile = .zeeho62
                config.zeehoFrameRate = .fps25
                config.zeehoBitrate = .auto
                ReceiverConfiguration.zeehoJPEGSessionOverride = false
            }
            // 1.6.2：故障诊断阶段 B 的定向探测——只影响本次会话，绝不写用户设置。
            if let rate = diagnosticProbeFrameRate {
                config.zeehoFrameRate = rate
                activeZeehoFrameRate = rate
            }
            if diagnosticProbeJPEG {
                ReceiverConfiguration.zeehoJPEGSessionOverride = true
            }
            if diagnosticSessionActive || diagnosticComboRunning {
                // 诊断会话：跳过开场动画，直接等 CarPlay 首帧；AE8 诊断强制新协议。
                config.zeehoIntro = false
                config.zeehoIntroStatic = false
                config.zeehoDiagnosticMode = true
                config.zeehoDiagnosticPage = (diagnosticComboRunning ? diagnosticComboPageProvider?() : nil)
                    ?? diagnosticPageSnapshot
                    ?? (diagnosticComboRunning ? ZeehoDiagnosticPage(title: CWL("CarWithin 一键诊断"),
                                                                     subtitle: CWL("组合检测"),
                                                                     currentHint: CWL("组合检测中…")) : nil)
                if diagnosticComboRunning {
                    let roundText = String(zeehoTestRound + 1)
                    let groupText = String((zeehoTestGroupIndex ?? -1) + 1)
                    log(CWL("[PAGE] combo page={1} test=0 r{2} g{3}", [
                        config.zeehoDiagnosticPage != nil ? "1" : "0", roundText, groupText
                    ]))
                }
                if zeehoTestGroupIndex == nil,
                   outputMode == .zeehoAE8
                    || (zeehoDisplayModel?.contains("AE8") == true)
                    || (recognizedZeehoModel?.contains("AE8") == true)
                    || effectiveZeehoPreset?.width == 1280 {
                    config.zeehoProfile = .zeehoAE8
                }
            }
            config.cfmotoBitrate = selectedCfmotoBitrate
            config.cfmotoEncodeProfile = selectedCfmotoEncodeProfile
            config.zeehoAutomaticAddress = usesAutomaticZeehoAddress
            config.zeehoAddress = (activeZeehoAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if ae8FallbackActive {
                // AE8 备用通道：不走极核 10711 媒体通道，改用 EasyConn 直连（内部参数）。
                config.zeehoAddress = nil
                config.zeehoAutomaticAddress = false
                config.cfmotoProfile = CfmotoProfile.ae8FiveFallback
                config.cfmotoAddress = nil
                log(CWL("[AE8-5] 本次使用备用通道（EasyConn 直连）"))
            }
            // 上一次连接没出画面时申请过 JPEG 回退：这里最后再覆盖一次，
            // 否则会被上面自适应/具体车型分支的 zeehoJPEGSessionOverride 盖掉（旧版的 JPEG 回退就是这样失效的）。
            if castJPEGFallbackPending, !testingCasting, !zeehoTestRunning {
                ReceiverConfiguration.zeehoJPEGSessionOverride = true
                log(CWL("本次按 JPEG 协商重试（只影响本次会话）"))
            }
        }
        if let profile = outputMode.motorcycleProfile {
            config.motorcycleProfile = profile
            if profile.transport == .erya {
                config.eryaVideoPort = UInt16(eryaVideoPortField.text ?? "") ?? 0
                config.eryaControlPort = UInt16(eryaControlPortField.text ?? "") ?? 0
            }
            config.motorcycleAddress = (motorcycleAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            config.motorcycleBluetoothID = UserDefaults.standard.string(forKey: motorcycleBluetoothKey).flatMap(UUID.init(uuidString:))
        }
        if let profile = cfmotoProfile {
            config.cfmotoAddress = (cfmotoAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            config.cfmotoProfile = profile
        }
        if let mode = outputMode.ninebotMode {
            config.ninebotAddress = (activeNinebotAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            config.ninebotMode = mode
        }
        if outputMode.usesInstrumentWiFi {
            let screen = view.window?.screen ?? UIScreen.main
            let orientation = view.window?.windowScene?.interfaceOrientation
            let rotation: Int
            switch orientation {
            case .landscapeLeft: rotation = 1
            case .portraitUpsideDown: rotation = 2
            case .landscapeRight: rotation = 3
            default: rotation = 0
            }
            config.tailingPhoneInfo = TailingPhoneInfo(package: Bundle.main.bundleIdentifier ?? "CarWithin",
                versionCode: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0,
                model: UIDevice.current.model, systemVersion: UIDevice.current.systemVersion,
                width: Int(screen.bounds.width * screen.scale), height: Int(screen.bounds.height * screen.scale), rotation: rotation)
        }
        if outputMode == .tailing {
            config.tailingAddress = (tailingAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        }
        config.carLifeEnabled = outputMode == .carLife
        let carLifeAddress = (carLifeAddressField.text ?? "").trimmingCharacters(in: .whitespaces)
        config.carLifeAddress = !config.carLifeEnabled || carLifeAddress.isEmpty ? nil : carLifeAddress
    }
    @objc private func toggleSettings() { revealSettings() }
    @objc private func driveChanged() {
        UserDefaults.standard.set(driveControl.selectedSegmentIndex == 1, forKey: "rightHandDrive")
    }
    @objc private func orientationChanged() {
        guard !running else { return }
        UserDefaults.standard.set(orientationControl.selectedSegmentIndex == 1, forKey: "portraitDisplay")
        updateVideoAspect()
        reloadVisibleSettings()
    }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        if fullscreenContainer != nil { return .landscape }
        return .all
    }
    @objc private func showFullscreen() {
        guard displayedVideo, fullscreenContainer == nil else { return }
        view.endEditing(true)
        NSLayoutConstraint.deactivate(inlineVideoConstraints)
        videoSurface.removeFromSuperview()
        let container = UIView(); container.backgroundColor = .black; container.translatesAutoresizingMaskIntoConstraints = false
        fullscreenContainer = container; view.addSubview(container); container.addSubview(videoSurface)
        videoSurface.translatesAutoresizingMaskIntoConstraints = false
        fullscreenConstraints = [container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor), container.topAnchor.constraint(equalTo: view.topAnchor),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor), videoSurface.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            videoSurface.trailingAnchor.constraint(equalTo: container.trailingAnchor), videoSurface.topAnchor.constraint(equalTo: container.topAnchor),
            videoSurface.bottomAnchor.constraint(equalTo: container.bottomAnchor)]
        NSLayoutConstraint.activate(fullscreenConstraints)
        // 不论 CarPlay 是否自己画了车辆按钮，都保留退出按钮，避免困在全屏里。
        addFullscreenExitButton(to: container)
        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(hideFullscreen))
        twoFingerTap.numberOfTouchesRequired = 2
        container.addGestureRecognizer(twoFingerTap)
        navigationController?.setNavigationBarHidden(true, animated: false)
        setNeedsStatusBarAppearanceUpdate(); setNeedsUpdateOfHomeIndicatorAutoHidden()
        // 全屏按钮统一请求横屏（iPhone 也转），退出时恢复竖屏。
        setNeedsUpdateOfSupportedInterfaceOrientations()
        view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { [weak self] _ in
            self?.log(CWL("请把手机/iPad 转到横屏以获得全屏画面"))
        }
    }

    private func addFullscreenExitButton(to container: UIView) {
        let exit = UIButton(type: .system)
        let icon = UIImage(systemName: "arrow.down.right.and.arrow.up.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium))
        exit.setImage(icon, for: .normal)
        exit.tintColor = .white
        exit.backgroundColor = .clear
        exit.layer.cornerRadius = 22
        exit.layer.borderWidth = 1
        exit.layer.borderColor = UIColor.white.withAlphaComponent(0.35).cgColor
        exit.layer.shadowColor = UIColor.black.cgColor
        exit.layer.shadowOpacity = 0.8
        exit.layer.shadowRadius = 2
        exit.layer.shadowOffset = .zero
        exit.accessibilityLabel = CWL("退出全屏")
        exit.addTarget(self, action: #selector(hideFullscreen), for: .touchUpInside)
        exit.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(exit)
        fullscreenExitButton = exit

        let constraints = [
            exit.widthAnchor.constraint(equalToConstant: 44), exit.heightAnchor.constraint(equalToConstant: 44),
            exit.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 8),
            exit.leadingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.leadingAnchor, constant: 8)]
        NSLayoutConstraint.activate(constraints)
        fullscreenConstraints += constraints
        refreshFullscreenExitButton()
    }
    private func refreshFullscreenExitButton() {
        guard let exit = fullscreenExitButton else { return }
        if exit.alpha < 1 {
            UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                exit.alpha = 1
            }
        }
        if let fullscreenFadeTimer {
            fullscreenFadeTimer.fireDate = Date(timeIntervalSinceNow: 5)
            return
        }
        let timer = Timer(timeInterval: 5, repeats: false) { [weak self, weak exit] _ in
            self?.fullscreenFadeTimer = nil
            UIView.animate(withDuration: 0.3, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                exit?.alpha = 0.3
            }
        }
        fullscreenFadeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func hideFullscreen() {
        guard let container = fullscreenContainer else { return }
        fullscreenFadeTimer?.invalidate()
        fullscreenFadeTimer = nil
        fullscreenExitButton = nil
        UIView.performWithoutAnimation {
            NSLayoutConstraint.deactivate(fullscreenConstraints)
            fullscreenConstraints = []
            videoSurface.removeFromSuperview()
            container.removeFromSuperview()
            fullscreenContainer = nil
            restoreInlineVideoSurface()
            // restore 会把 videoSurface 加到最上层；把按钮重新置顶，否则退出全屏后“全屏按钮丢失”。
            inlineVideoContainer.bringSubviewToFront(videoActions)
            navigationController?.setNavigationBarHidden(false, animated: false)
            setNeedsUpdateOfSupportedInterfaceOrientations()
            view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
            setNeedsStatusBarAppearanceUpdate()
            setNeedsUpdateOfHomeIndicatorAutoHidden()
            view.layoutIfNeeded()
        }
        pictureInPicture.sourceMayBeReady()
    }

    private func restoreInlineVideoSurface() {
        // 1.5.89：视频层插在底图下面，未投屏时露出的永远是底图。
        inlineVideoContainer.insertSubview(videoSurface, belowSubview: idlePreviewImageView)
        inlineVideoConstraints = [
            videoSurface.leadingAnchor.constraint(equalTo: inlineVideoContainer.leadingAnchor),
            videoSurface.trailingAnchor.constraint(equalTo: inlineVideoContainer.trailingAnchor),
            videoSurface.topAnchor.constraint(equalTo: inlineVideoContainer.topAnchor),
            videoSurface.bottomAnchor.constraint(equalTo: inlineVideoContainer.bottomAnchor)
        ]
        NSLayoutConstraint.activate(inlineVideoConstraints)
    }

    @objc private func networkNameChanged() {
        passwordLoadedForSSID = nil
        passwordField.text = ""; openNetworkSwitch.isOn = false; passwordStatus.text = ""
        // No table rebuild while the user is typing an SSID or composing Chinese text.
        refreshNetworkSummary()
    }
    @objc private func loadWiFiPassword() {
        let ssid = ssidField.text ?? ""
        // Merely revisiting the name field must not overwrite an edited password with Keychain.
        guard passwordLoadedForSSID != ssid else { return }
        passwordLoadedForSSID = ssid
        do {
            if let saved = try WiFiCredentials.password(for: ssid) {
                passwordField.text = saved; openNetworkSwitch.isOn = saved.isEmpty
                passwordStatus.text = WiFiCredentials.isTemporary(for: ssid)
                    ? WiFiCredentials.temporaryNotice : CWL("已读取保存的 Wi-Fi 配置")
            }
        } catch {
            if (error as NSError).domain == NSOSStatusErrorDomain,
               (error as NSError).code == Int(errSecMissingEntitlement) {
                passwordStatus.text = CWL("当前签名无法读取钥匙串（-34018）。请手动输入 Wi-Fi 密码，密码仅在本次 App 运行期间保留。")
            } else { passwordStatus.text = CWL("无法读取已保存的密码，请重新输入。") }
        }
    }
    private func refreshNetworkSummary() {
        let name = ssidField.text ?? ""
        connectionHelp.isHidden = false
        if needsNetworkDetails, !name.isEmpty {
            networkSummary.text = CWL("CarPlay Wi-Fi 预设：{1}", [String(describing: name)])
        } else if needsNetworkDetails {
            networkSummary.text = CWL("请在设置中添加或选择 Wi-Fi 预设。")
        } else {
            networkSummary.text = CWL("让两台设备连接同一个 Wi-Fi。")
        }
    }
    @objc private func detectNetwork() { refreshCurrentNetwork(requestPermission: true) }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard awaitingNetworkPermission, manager.authorizationStatus != .notDetermined else { return }
        awaitingNetworkPermission = false
        guard activeWiFiForm != nil else { return }
        refreshCurrentNetwork(requestPermission: true)
    }
    private func refreshCurrentNetwork(requestPermission: Bool) {
        guard canDetectWiFiName, !running, !waitingForNetwork, !fetchingNetwork, needsNetworkDetails,
              requestPermission || (activeWiFiForm == nil && (ssidField.text ?? "").isEmpty) else { return }
        let authorization = locationManager.authorizationStatus
        if authorization == .notDetermined, requestPermission {
            awaitingNetworkPermission = true; locationManager.requestWhenInUseAuthorization(); return
        }
        guard authorization == .authorizedWhenInUse || authorization == .authorizedAlways else {
            if requestPermission {
                passwordStatus.text = CWL("可以手动填写 Wi-Fi 名称，也可允许定位后自动读取。")
                reloadVisibleSettings()
            }
            return
        }
        fetchingNetwork = true
        let previousSSID = ssidField.text
        let form = activeWiFiForm
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            DispatchQueue.main.async {
                guard let self else { return }; self.fetchingNetwork = false
                guard !self.running, !self.ssidField.isFirstResponder, !self.passwordField.isFirstResponder,
                      self.ssidField.text == previousSSID, self.activeWiFiForm == form, !self.waitingForNetwork else { return }
                guard let network else {
                    if requestPermission {
                        self.passwordStatus.text = CWL("无法读取 Wi-Fi 名称，请手动填写。")
                        self.reloadVisibleSettings()
                    }
                    return
                }
                if self.ssidField.text != network.ssid {
                    self.ssidField.text = network.ssid; self.networkNameChanged(); self.loadWiFiPassword()
                }
                self.refreshNetworkSummary()
                if requestPermission { self.reloadVisibleSettings() }
            }
        }
    }
    @objc private func forgetWiFiPassword() {
        let ssid = ssidField.text ?? ""
        guard !ssid.isEmpty else { return }
        do {
            try WiFiCredentials.forget(ssid)
            WiFiPresetStore.remove(ssid)
            if let next = WiFiPresetStore.selected() { applyWiFiPreset(next) }
            else {
                ssidField.text = ""; passwordField.text = ""; channelField.text = "36"; openNetworkSwitch.isOn = false
                passwordLoadedForSSID = nil
                refreshWiFiPresetMenu(); refreshNetworkSummary()
            }
            passwordStatus.text = CWL("已删除 Wi-Fi 预设“{1}”", [String(describing: ssid)])
        } catch { passwordStatus.text = CWL("无法删除 Wi-Fi 预设：{1}", [String(describing: error.localizedDescription)]) }
    }
    private func saveSettings(_ config: ReceiverConfiguration) -> Bool {
        let saveWiFi = needsNetworkDetails
        do { if saveWiFi { try WiFiCredentials.save(config.password, for: config.ssid) } }
        catch { statusLabel.text = CWL("无法安全保存 Wi-Fi 密码，请重试。"); return false }
        if saveWiFi {
            passwordStatus.text = WiFiCredentials.savedMessage(for: config.ssid)
            UserDefaults.standard.set(config.ssid, forKey: "wifiSSID")
            UserDefaults.standard.set(Int(config.wifiChannel), forKey: "wifiChannel")
            WiFiPresetStore.upsert(ssid: config.ssid, channel: config.wifiChannel, isOpen: openNetworkSwitch.isOn)
            refreshWiFiPresetMenu()
        }
        audioSettingChanged()
        UserDefaults.standard.set(resolutionControl.selectedSegmentIndex, forKey: "displayResolutionIndex")
        saveDisplaySettings()
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex != 0, forKey: "pictureInPictureEnabled")
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex, forKey: "pictureInPictureTiming")
        UserDefaults.standard.set(videoOutputSwitch.isOn, forKey: "videoOutputEnabled")
        saveHeadUnitOutput()
        if config.videoOutputPort != nil { saveBrowserPorts() }
        if modeControl.selectedSegmentIndex != 2 { UserDefaults.standard.set(config.name, forKey: "receiverName") }
        return true
    }
    /// 1.5.75：按键监听（诊断用），只收 0x10350/0x20 与映射日志。
    var diagnosticKeyListenActive = false
    var diagnosticKeySamples: [String] = []
    func diagnosticStartKeyListen() {
        diagnosticKeySamples.removeAll()
        diagnosticKeyListenActive = true
    }
    func diagnosticStopKeyListen() -> [String] {
        diagnosticKeyListenActive = false
        return diagnosticKeySamples
    }

    /// 1.5.76：断线自愈——30 秒内连续 3 次“会话失效/解码连续失败/会话关闭”信号触发一次。
    private var healTroubleTimes: [TimeInterval] = []
    private var lastHealAt: TimeInterval = 0

    private func performZeehoSelfHeal() {
        guard running else { return }
        log(CWL("[HEAL] 断线自愈：补发开始投屏 + 关键帧，3 秒后仍无首帧则仅重连仪表"))
        receiver.reassertZeeho(reason: CWL("断线自愈"))
        receiver.requestKeyFrame(reason: CWL("断线自愈"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.running else { return }
            self.receiver.nudgeZeehoIfStale(threshold: 0)
        }
    }

    /// 1.5.75：把诊断页渲染到手机预览框，显示内容与仪表一致（1 秒 1 帧节流，避免耗电）。
    private var lastPagePreviewAt: TimeInterval = 0
    func diagnosticPreviewPage(_ page: ZeehoDiagnosticPage?) {
        guard let page else {
            testPatternPreview.image = nil
            if !testingCasting { testPatternPreview.isHidden = true }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPagePreviewAt >= 1.0 else { return }
        lastPagePreviewAt = now
        let size = zeehoSourcePreset ?? InstrumentFrameSize(width: 1024, height: 488)
        guard let buffer = ZeehoDiagnosticCanvas().render(page, width: size.width, height: size.height) else { return }
        let ci = CIImage(cvPixelBuffer: buffer)
        guard let cg = testPatternContext.createCGImage(ci, from: ci.extent) else { return }
        testPatternPreview.image = UIImage(cgImage: cg)
        testPatternPreview.contentMode = .scaleAspectFit
        testPatternPreview.isHidden = false
    }

    /// 诊断用：补发一次关键帧请求（首帧等待前）。
    func diagnosticRequestKeyframe() {
        receiver.requestKeyFrame(reason: "诊断首帧")
    }

    /// 诊断用：注入一次合成触摸，验证输入链路（仪表的实际反应需肉眼确认）。
    func diagnosticInjectTouch() -> Bool {
        guard running else { return false }
        receiver.touches(source: "local", [TouchPoint(id: 0, x: 0.5, y: 0.5)])
        return true
    }

    @objc private func testSameDeviceTransport() {
        guard !running else {
            statusLabel.text = CWL("请先停止 CarPlay，再测试本机传输。")
            saveTransportProbeResult(CWL("blocked: CarPlay 正在运行"))
            return
        }
        let result = runSameDeviceTransportProbe()
        statusLabel.text = result.ok ? CWL("本机传输能力可用") : CWL("本机传输能力不可用")
        log(result.ok ? CWL("CoreAccessories 已创建并发布 protocol-4 iAP2 endpoint")
            : CWL("CoreAccessories 传输测试失败：{1}", [result.detail]))
        saveTransportProbeResult(result.ok ? CWL("success: CoreAccessories 已发布 protocol-4 iAP2 endpoint")
            : "failure: \(result.detail)")
    }

    /// 诊断用：发布一次本机 CoreAccessories 端点，验证 iAP2 传输栈可用。
    @discardableResult
    func diagnosticSameDeviceSelfTest() -> (ok: Bool, detail: String) {
        guard !running else { return (false, CWL("正在投屏，跳过")) }
        let result = runSameDeviceTransportProbe()
        return (result.ok, result.detail)
    }

    private func runSameDeviceTransportProbe() -> (ok: Bool, detail: String) {
        transportProbe.stop()
        do {
            let identifier = "CarWithin-Transport-Probe-\(UUID().uuidString)"
            try transportProbe.start(withIdentifier: identifier, transportType: 2)
            transportProbe.stop()
            return (true, CWL("可用"))
        } catch {
            transportProbe.stop()
            return (false, error.localizedDescription)
        }
    }
    private func saveTransportProbeResult(_ result: String) {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let value = "\(ISO8601DateFormatter().string(from: Date()))\n\(result)\n"
        do {
            try value.write(to: documents.appendingPathComponent("transport-probe.txt"), atomically: true, encoding: .utf8)
        } catch {
            log(CWL("无法保存传输测试结果：{1}", [String(describing: error.localizedDescription)]))
        }
    }
    private func loadIdentity() {
        let importing = ProcessInfo.processInfo.arguments.contains("--import-mfi-identity")
        do {
            if importing {
                identity = try AccessoryIdentityStore.importFromDocuments()
                log(CWL("MFi 身份验证通过并已保存到本机 Keychain"))
                saveIdentityImportResult(CWL("success: MFi 身份已验证并保存到 Keychain"))
            } else if let keychainIdentity = try? AccessoryIdentityStore.load() {
                identity = keychainIdentity
                log(CWL("已从 Keychain 载入 MFi 身份，ECDSA 自检通过"))
            } else {
                identity = try AccessoryIdentityStore.loadFromBundle()
                log(CWL("已从内置资源载入 MFi 身份，ECDSA 自检通过"))
            }
            startButton.isEnabled = true
            statusLabel.text = CWL("可以开始连接")
            log(CWL("系统：{1} {2} · {3} · 机型标识 {4}", [UIDevice.current.systemName, UIDevice.current.systemVersion,
                UIDevice.current.model, Self.hardwareIdentifier()]))
        } catch {
            identity = nil
            statusLabel.text = CWL("尚未导入有效的 MFi 身份"); startButton.isEnabled = false
            log(CWL("请通过 Documents/IdentityImport 导入 certificate.p7b、leaf.cer 和 private.x963。错误：{1}", [String(describing: error.localizedDescription)]))
            if importing { saveIdentityImportResult("failure: \(error.localizedDescription)") }
        }
        if identity != nil, let reason = pendingAutoStartReason {
            pendingAutoStartReason = nil
            handleAutoStart(reason: reason)
        }
    }
    private func saveIdentityImportResult(_ result: String) {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let value = "\(ISO8601DateFormatter().string(from: Date()))\n\(result)\n"
        do {
            try value.write(to: documents.appendingPathComponent("identity-import-result.txt"), atomically: true, encoding: .utf8)
        } catch {
            log(CWL("无法保存身份导入结果：{1}", [String(describing: error.localizedDescription)]))
        }
    }

    /// 自动启动前必须确认当前 Wi-Fi 是选中的仪表 Wi-Fi，且（按设置）仪表蓝牙已连接。
    private var autoStartReadiness: Bool {
        let expected = (WiFiPresetStore.selected()?.ssid ?? ssidField.text ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard ReceiverConfiguration.wifiIPv4Address() != nil else { return false }
        let ssidOK = !expected.isEmpty && currentWiFiName?.caseInsensitiveCompare(expected) == .orderedSame
        guard ssidOK || instrumentWiFiProbeOK else { return false }
        switch AutoStartPolicy.shared.requirement {
        case .wifiOnly:
            return true
        case .wifiAndBluetooth:
            let snapshot = VehicleAutoStartManager.shared.snapshot
            let bound = snapshot.boundBLEUUID != nil || snapshot.boundClassicUID != nil
            return bound && (snapshot.bleConnected || snapshot.classicConnected)
        }
    }

    /// SSID 权限不稳定时，用 10930 的 PXC 探测确认当前 Wi-Fi 确实是仪表。
    private func updateInstrumentWiFiProbe() {
        guard AutoStartPolicy.shared.masterEnabled, !running,
              !probingInstrumentWiFi,
              ProcessInfo.processInfo.systemUptime - lastInstrumentWiFiProbeAt > 4,
              let local = ReceiverConfiguration.wifiIPv4Address(),
              let target = instrumentTargetIP(local: local) else { return }
        probingInstrumentWiFi = true
        lastInstrumentWiFiProbeAt = ProcessInfo.processInfo.systemUptime
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let started = ProcessInfo.processInfo.systemUptime
            let ok = PxcAutoStartProbe.verify(localIP: local, targetIP: target, phoneType: .iOS)
            let cost = ProcessInfo.processInfo.systemUptime - started
            DispatchQueue.main.async {
                guard let self else { return }
                self.probingInstrumentWiFi = false
                if self.lastProbeOK != ok {
                    self.lastProbeOK = ok
                    self.log(CWL("[PROBE] 10930 {1} → {2}（{3} ms）",
                                 [target, ok ? CWL("通过") : CWL("未通过"),
                                  String(format: "%.0f", cost * 1000)]))
                }
                self.instrumentWiFiProbeOK = ok
                self.instrumentWiFiProbeSettled = true
            }
        }
    }

    /// 仪表目标 IP：手动地址优先，其次上次发现的地址，最后同网段 .1。
    private func instrumentTargetIP(local: String) -> String? {
        let explicit = (activeZeehoAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !usesAutomaticZeehoAddress, !explicit.isEmpty {
            if ReceiverConfiguration.isValidInstrumentTarget(explicit, local: local) {
                return explicit
            }
            log(CWL("[WIFI] 手动 IP {1} 与当前网段 {2} 不符，改用自动", [explicit, local]))
        }
        let parts = local.split(separator: ".")
        guard parts.count == 4 else { return nil }
        let prefix = parts[0...2].joined(separator: ".")
        // 上次保存的地址只在同网段时用，避免拿旧网络的 IP 去探测。
        if let saved = UserDefaults.standard.string(forKey: TailingDiscovery.savedAddressKey), !saved.isEmpty,
           ReceiverConfiguration.isValidInstrumentTarget(saved, local: local) {
            return saved
        }
        if let remembered = rememberedInstrumentWiFi,
           WiFiFastHandoffPolicy.isOnRememberedInstrument(currentLocal: local, remembered: remembered),
           ReceiverConfiguration.isValidInstrumentTarget(remembered.gateway, local: local) {
            return remembered.gateway
        }
        return prefix + ".1"
    }

    /// 10930 真探测：确认当前 Wi-Fi 确实能连到仪表，而不只是“有个 IP”。
    private func verifyInstrumentNetwork(completion: @escaping (Bool) -> Void) {
        guard let local = ReceiverConfiguration.wifiIPv4Address(),
              let target = instrumentTargetIP(local: local) else {
            completion(false)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let started = ProcessInfo.processInfo.systemUptime
            // 上游 1.0.9：极核探测用 phoneType=iOS；失败再回落 Android 兼容旧固件。
            var ok = PxcAutoStartProbe.verify(localIP: local, targetIP: target, phoneType: .iOS)
            if !ok {
                ok = PxcAutoStartProbe.verify(localIP: local, targetIP: target, phoneType: .android)
            }
            let cost = ProcessInfo.processInfo.systemUptime - started
            DispatchQueue.main.async {
                self.log(CWL("[PROBE] 10930 {1} → {2}（{3} ms）",
                             [target, ok ? CWL("通过") : CWL("未通过"),
                              String(format: "%.0f", cost * 1000)]))
                completion(ok)
            }
        }
    }

    private var fetchingCurrentWiFiName = false
    private func updateCurrentWiFiName() {
        guard canDetectWiFiName, !fetchingCurrentWiFiName else { return }
        fetchingCurrentWiFiName = true
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            DispatchQueue.main.async {
                guard let self else { return }
                self.fetchingCurrentWiFiName = false
                self.currentWiFiName = network?.ssid
            }
        }
    }

    @objc private func zeehoWakeAutoChanged() {
        UserDefaults.standard.set(zeehoWakeAutoStart.isOn, forKey: "zeehoWakeAutoStart")
    }

    @objc private func zeehoKeepMirrorChanged() {
        AutoStartPolicy.shared.autoWakeEnabled = zeehoKeepMirrorSwitch.isOn
        UserDefaults.standard.set(zeehoKeepMirrorSwitch.isOn, forKey: "zeehoKeepMirror")
        log(CWL("自动唤醒：{1}", [zeehoKeepMirrorSwitch.isOn ? CWL("开启") : CWL("关闭")]))
    }

    @objc private func autoReconnectSwitchChanged() {
        AutoStartPolicy.shared.masterEnabled = autoReconnectSwitch.isOn
        log(CWL("自动重连：{1}", [autoReconnectSwitch.isOn ? CWL("开启") : CWL("关闭")]))
    }

    @objc private func requirementSwitchChanged() {
        AutoStartPolicy.shared.requirement = requirementSwitch.isOn ? .wifiAndBluetooth : .wifiOnly
        log(CWL("自动连接要求：{1}", [requirementSwitch.isOn ? CWL("Wi-Fi + 蓝牙") : CWL("只认 Wi-Fi")]))
    }

    @objc private func autoStartOnLaunchSwitchChanged() {
        AutoStartPolicy.shared.autoStartOnLaunchEnabled = autoStartOnLaunchSwitch.isOn
        log(CWL("启动 App 自动投屏：{1}", [autoStartOnLaunchSwitch.isOn ? CWL("开启") : CWL("关闭")]))
    }

    @objc private func bluetoothWakeSwitchChanged() {
        if bluetoothWakeSwitch.isOn {
            guard ZeehoWakeStore.load() != nil else {
                bluetoothWakeSwitch.setOn(false, animated: true)
                alert(CWL("还没有账号资料"), CWL("请先登录极核账号并获取唤醒密钥。"))
                return
            }
            let snap = VehicleAutoStartManager.shared.snapshot
            guard snap.boundBLEUUID != nil || snap.boundClassicUID != nil else {
                bluetoothWakeSwitch.setOn(false, animated: true)
                alert(CWL("还没有绑定仪表蓝牙"), CWL("请先在「蓝牙绑定」里绑定车机蓝牙。"))
                return
            }
        }
        AutoStartPolicy.shared.backgroundWakeEnabled = bluetoothWakeSwitch.isOn
        log(CWL("蓝牙唤醒 App：{1}", [bluetoothWakeSwitch.isOn ? CWL("开启") : CWL("关闭")]))
    }

    private func handleAutoStart(reason: String) {
        if diagnosticSuppressAutoStart {
            log(CWL("自动启动（{1}）：诊断切换中，忽略", [reason]))
            return
        }
        if autoReconnectWaiting, !running, !waitingForNetwork {
            // 新的蓝牙边沿：重置次数，重新给 3 次机会。
            if autoReconnectAttempt >= 3 {
                autoReconnectAttempt = 0
                autoReconnectExhaustedLogged = false
                log(CWL("[RC] 新的蓝牙事件，重置重试次数"))
            }
            // 先等 3 秒：只是路过/蓝牙抖一下就不投，稳定连上才恢复。
            scheduleSettleAutoReconnect(reason: reason)
            return
        }
        guard !running, !waitingForNetwork else {
            if running, outputMode.zeehoProfile != nil {
                // 已经投屏时又收到车机蓝牙事件：说明仪表可能刚回来，补发一次开始投屏把它拉回投屏页。
                receiver.reassertZeeho(reason: CWL("自动启动触发"))
                log(CWL("自动启动（{1}）：已在投屏，补发一次开始投屏", [reason]))
            } else {
                log(CWL("自动启动（{1}）：已在运行或正在连接，忽略", [reason]))
            }
            return
        }
        guard identity != nil else {
            pendingAutoStartReason = reason
            log(CWL("自动启动（{1}）：等待 MFi 身份", [reason]))
            return
        }
        // BLE 自动启动时如果已配好唤醒密钥，先解锁 10930，否则 CarPlay 会因端口没开而失败。
        if reason.localizedCaseInsensitiveContains("BLE"),
           ZeehoWakeStore.load() != nil, zeehoWakeAutoStart.isOn {
            log(CWL("自动启动（{1}）：先 BLE 解锁 10930", [reason]))
            beginAutoStartBackgroundTask()
            autoWakeStartPending = true
            startZeehoBleWake()
            return
        }
        log(CWL("自动启动 CarPlay：{1}", [reason]))
        beginAutoStartBackgroundTask()
        performingAutoStart = true
        defer { performingAutoStart = false }
        toggleReceiver()
    }

    private func handleAutoStop(reason: String) {
        // 自动停止不是用户手动停止：不写手动停止抑制，否则仪表马上回来也起不来。
        AutoStartCoordinator.shared.noteAutoStop()
        let wasCasting = running
        let linkLoss = reason.contains(CWL("蓝牙已断开"))
        if linkLoss {
            autoReconnectSettleTask?.cancel(); autoReconnectSettleTask = nil
        }
        guard running || waitingForNetwork else {
            log(CWL("自动停止（{1}）：当前没有会话", [reason]))
            if linkLoss, wasCasting { enterAutoReconnectWaiting(reason: reason) }
            return
        }
        log(CWL("自动停止 CarPlay：{1}", [reason]))
        if linkLoss { autoStoppingForLinkLoss = true }
        stop()
        autoStoppingForLinkLoss = false
        if linkLoss, wasCasting { enterAutoReconnectWaiting(reason: reason) }
    }

    // MARK: - 自动重连（linkLost → 等事件 → 探测 → 启动）

    /// 链路丢失后进入等待：不轮询、不扫描，等 BLE/Wi-Fi/前台事件。
    private func enterAutoReconnectWaiting(reason: String) {
        guard outputMode.zeehoProfile != nil, AutoStartPolicy.shared.masterEnabled else { return }
        autoReconnectWaiting = true
        autoReconnectAttempt = 0
        autoReconnectNetworkMisses = 0
        autoReconnectExhaustedLogged = false
        autoReconnectRetry?.cancel(); autoReconnectRetry = nil
        autoReconnectSettleTask?.cancel(); autoReconnectSettleTask = nil
        statusLabel.text = CWL("信号源丢失，正在等待仪表回来…")
        log(CWL("[RC] 信号源丢失（{1}），进入等待仪表回来", [reason]))
        refreshHomeHeaderAndButtons()
        refreshInlinePreview()
    }

    private func cancelAutoReconnectWaiting() {
        guard autoReconnectWaiting else { return }
        autoReconnectWaiting = false
        autoReconnectAttempt = 0
        autoReconnectRetry?.cancel(); autoReconnectRetry = nil
        autoReconnectSettleTask?.cancel(); autoReconnectSettleTask = nil
        autoReconnectStarting = false
        autoReconnectExhaustedLogged = false
        log(CWL("[RC] 已取消等待仪表回来"))
        statusLabel.text = CWL("未启动")
        refreshHomeHeaderAndButtons()
        refreshInlinePreview()
    }

    /// 手机是否在仪表所在网络：优先比较本机 IP 与上次仪表地址的前三段。
    private func onInstrumentNetwork() -> Bool {
        guard let local = ReceiverConfiguration.wifiIPv4Address() else { return false }
        let localPrefix = local.split(separator: ".").prefix(3).joined(separator: ".")
        if let saved = UserDefaults.standard.string(forKey: TailingDiscovery.savedAddressKey), !saved.isEmpty {
            let savedPrefix = saved.split(separator: ".").prefix(3).joined(separator: ".")
            if savedPrefix != localPrefix { return false }
        }
        return true
    }

    /// 蓝牙回来后先等 3 秒再恢复：避免只是路过、蓝牙抖一下就启动。
    private func scheduleSettleAutoReconnect(reason: String) {
        autoReconnectSettleTask?.cancel()
        log(CWL("[RC] 蓝牙已回来，等 3 秒确认稳定（{1}）", [reason]))
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.autoReconnectWaiting, !self.running else { return }
            let snapshot = VehicleAutoStartManager.shared.snapshot
            guard snapshot.bleConnected || snapshot.classicConnected else {
                self.log(CWL("[RC] 3 秒内蓝牙又断开，继续等待"))
                return
            }
            self.attemptAutoReconnect(reason: reason)
        }
        autoReconnectSettleTask = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private func attemptAutoReconnect(reason: String) {
        guard autoReconnectWaiting, !running, !waitingForNetwork else { return }
        guard AutoStartPolicy.shared.masterEnabled else { return }
        // 同一时刻只允许一个自动重连启动流程；探测/预检/启动期间忽略新的触发。
        guard !autoReconnectStarting, !castPreflightInFlight else { return }
        autoReconnectRetry?.cancel(); autoReconnectRetry = nil
        // 不再比 IP 前缀：直接 10930 探测，探测不过才退避，避免旧地址把重连卡死。
        autoReconnectStarting = true
        verifyInstrumentNetwork { [weak self] ok in
            guard let self else { return }
            self.autoReconnectStarting = false
            guard self.autoReconnectWaiting, !self.running else { return }
            guard ok else {
                self.autoReconnectNetworkMisses += 1
                self.log(CWL("[RC] 10930 探测失败：当前 Wi-Fi 不是仪表网络"))
                self.scheduleAutoReconnectRetry(after: self.nextNetworkBackoff())
                return
            }
            self.autoReconnectNetworkMisses = 0
            self.beginAutoReconnectStart(reason: reason)
        }
    }

    private func nextNetworkBackoff() -> TimeInterval {
        let steps: [TimeInterval] = [3, 5, 10, 30, 60]
        return steps[min(autoReconnectNetworkMisses, steps.count - 1)]
    }

    private func beginAutoReconnectStart(reason: String) {
        guard autoReconnectWaiting, !running, !waitingForNetwork else { return }
        guard !autoReconnectStarting, !castPreflightInFlight else { return }
        // 3 次用完后不要永久卡死：距上次尝试超过 60 秒，允许重新开一轮。
        if autoReconnectAttempt >= 3,
           ProcessInfo.processInfo.systemUptime - autoReconnectLastAttemptAt > 60 {
            autoReconnectAttempt = 0
            autoReconnectExhaustedLogged = false
            log(CWL("[RC] 距上次尝试超过 60 秒，重新开始一轮"))
        }
        guard autoReconnectAttempt < 3 else {
            if !autoReconnectExhaustedLogged {
                autoReconnectExhaustedLogged = true
                log(CWL("[RC] 已尝试 3 次，继续等待下一次事件"))
            }
            return
        }
        autoReconnectAttempt += 1
        autoReconnectLastAttemptAt = ProcessInfo.processInfo.systemUptime
        autoReconnectExhaustedLogged = false
        log(CWL("[RC] 第 {1}/3 次尝试启动（触发：{2}）", [String(autoReconnectAttempt), reason]))
        autoReconnectStarting = true
        performingAutoStart = true
        toggleReceiver()
        performingAutoStart = false
        if !running, !waitingForNetwork, !castPreflightInFlight {
            autoReconnectStarting = false
            log(CWL("[RC] 启动没有进入连接流程，稍后重试"))
            scheduleAutoReconnectRetry(after: 5)
        }
    }

    private func scheduleAutoReconnectRetry(after delay: TimeInterval) {
        guard autoReconnectWaiting, autoReconnectAttempt < 3, !running else { return }
        autoReconnectRetry?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.autoReconnectWaiting, !self.running else { return }
            self.attemptAutoReconnect(reason: CWL("重试"))
        }
        autoReconnectRetry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func handleBlackCarPlayOnce() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - blackRestartAt > 120 else { return }
        guard running, outputMode.zeehoProfile != nil, !testingCasting, !zeehoTestRunning else { return }
        blackRestartAt = now
        log(CWL("[BLACK] CarPlay 源画面全黑，重启一次 CarPlay 会话"))
        stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, !self.running, self.outputMode.zeehoProfile != nil else { return }
            self.performingAutoStart = true
            self.toggleReceiver()
            self.performingAutoStart = false
        }
    }

    private func showCarPlayMissingOnce() {
        guard running, !carPlayMissingShown, outputMode.zeehoProfile != nil else { return }
        carPlayMissingShown = true
        let now = ReceiverConfiguration.wifiIPv4Address()
        log(CWL("[CARPLAY] 30 秒没有源画面：本机 {1}，启动时 {2}",
                 [now ?? "-", castStartIPv4 ?? "-"]))
        if let now, let start = castStartIPv4, now != start {
            log(CWL("[WIFI] 本机 IP 已变化，不弹旧提示，直接按新地址重连"))
            stop()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, !self.running else { return }
                self.toggleReceiver()
            }
            return
        }
        alert(CWL("CarPlay 没有出画"),
              CWL("仪表已连接，但 iPhone 的 CarPlay 画面没有送过来（常见于旧版 iOS）。欢迎动画会继续显示；可尝试重启 CarPlay 或手机后再试。"))
    }

    /// 验证绑定的蓝牙是不是这台仪表：有 B354 就用唤醒密钥握手，没有则提示不支持。
    private func verifyBluetoothBinding() {
        let snap = VehicleAutoStartManager.shared.snapshot
        guard let id = snap.boundBLEUUID else {
            alert(CWL("还没有绑定 BLE 蓝牙"), CWL("请先在「蓝牙绑定」里绑定仪表蓝牙。"))
            return
        }
        guard let material = ZeehoWakeStore.load() else {
            alert(CWL("还没有唤醒密钥"), CWL("验证绑定需要登录极核账号获取密钥，用来确认是不是这台车。"))
            return
        }
        VehicleAutoStartManager.shared.releaseForWake()
        zeehoBleWake?.stop()
        let wake = ZeehoBleWake(token: material.token, key: material.key)
        zeehoBleWake = wake
        log(CWL("[VERIFY] 开始验证绑定蓝牙 \(snap.boundBLEName ?? "")"))
        wake.onLog = { [weak self] message in self?.log(CWL("[VERIFY] ") + message) }
        wake.onReady = { [weak self] in
            guard let self else { return }
            let result = CWL("通过 · 绑定的是这台仪表，支持 BLE 唤醒")
            self.log(CWL("[VERIFY] ") + result)
            UserDefaults.standard.set(result, forKey: "zeehoBindingVerifyResult")
            // 不要在 BLE 回调里释放对象：延迟一拍再 stop，避免 use-after-free。
            let pending = self.zeehoBleWake
            self.zeehoBleWake = nil
            DispatchQueue.main.async { pending?.stop() }
            VehicleAutoStartManager.shared.resumeAfterWake()
            self.alert(CWL("验证通过"), result)
        }
        wake.onFailure = { [weak self] reason in
            guard let self else { return }
            let result: String
            if reason.contains("B354") {
                result = CWL("已连接 · 该车型不支持 BLE 唤醒")
            } else if reason.contains("pairing") || reason.contains("配对") {
                result = CWL("连接失败 · 配对异常，请在系统蓝牙里忽略设备后重新绑定")
            } else if reason.contains("握手") || reason.contains("0x5") {
                result = CWL("握手失败 · 可能绑定了别的仪表，或密钥不匹配")
            } else {
                result = CWL("失败 · ") + reason
            }
            self.log(CWL("[VERIFY] ") + result)
            UserDefaults.standard.set(result, forKey: "zeehoBindingVerifyResult")
            let pending = self.zeehoBleWake
            self.zeehoBleWake = nil
            DispatchQueue.main.async { pending?.stop() }
            VehicleAutoStartManager.shared.resumeAfterWake()
            self.alert(CWL("验证结果"), result)
        }
        wake.startBound(identifier: id, name: snap.boundBLEName)
    }

    private var vehicleStatusTimer: Timer?
    private var bleDiagTimer: Timer?

    /// 每 30 秒记录一次 BLE 真实状态：本 App 连接 / 系统层连接 / 音频路由。
    private func startBLEDiagnostics() {
        guard bleDiagTimer == nil else { return }
        logBLEDiagnostics()
        bleDiagTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.logBLEDiagnostics()
        }
        RunLoop.main.add(bleDiagTimer!, forMode: .common)
    }

    private func stopBLEDiagnostics() {
        bleDiagTimer?.invalidate()
        bleDiagTimer = nil
    }

    private func logBLEDiagnostics() {
        let snap = VehicleAutoStartManager.shared.snapshot
        let route = AVAudioSession.sharedInstance().currentRoute.outputs
            .map { "\($0.portName)[\($0.portType.rawValue)]" }
            .joined(separator: ", ")
        log("[BLE-DIAG] 本App=\(snap.bleConnected ? "已连" : "未连")"
            + " 经典=\(snap.classicConnected ? "已连" : "未连")"
            + " 绑定=\(snap.boundBLEName ?? "-")"
            + " 状态=\(snap.bluetoothState.rawValue)"
            + " 路由=\(route.isEmpty ? "无" : route)")
        VehicleAutoStartManager.shared.logSystemConnected()
    }

    /// 车况角标：投屏期间每 60 秒用账号接口取电量/续航，画一条小状态条。
    private func startVehicleStatusPolling() {
        guard vehicleStatusTimer == nil else { return }
        refreshVehicleStatus()
        vehicleStatusTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.refreshVehicleStatus()
        }
        RunLoop.main.add(vehicleStatusTimer!, forMode: .common)
    }

    private func stopVehicleStatusPolling() {
        vehicleStatusTimer?.invalidate()
        vehicleStatusTimer = nil
        receiver.setBMSOverlay(nil, configuration: ANTBMSCardConfiguration())
    }

    private func refreshVehicleStatus() {
        guard running, outputMode.zeehoProfile != nil else { return }
        let token = UserDefaults.standard.string(forKey: "zeehoManualAccessToken") ?? ""
        let userId = UserDefaults.standard.string(forKey: "zeehoLoginUserId") ?? ""
        let vin = UserDefaults.standard.string(forKey: "zeehoVehicleVin") ?? ""
        guard !token.isEmpty, !vin.isEmpty else { return }
        ZeehoNativeLoginAPI.detail(token: token, userId: userId, vin: vin) { [weak self] result in
            guard let self, case .success(let data) = result else { return }
            let soc = Self.firstNumber(data, keys: ["soc", "batterySoc", "electricQuantity", "batteryPercent", "powerPercent"])
            let range = Self.firstNumber(data, keys: ["remainingMileage", "remainRange", "range", "endurance", "canRunMileage"])
            let charging = Self.chargingFlag(data)
            DispatchQueue.main.async {
                self.updateVehicleOverlay(soc: soc, range: range, charging: charging)
            }
        }
    }

    private static func firstNumber(_ dictionary: [String: Any], keys: [String]) -> Double? {
        for key in keys {
            if let value = dictionary[key] as? NSNumber { return value.doubleValue }
            if let value = dictionary[key] as? String, let number = Double(value) { return number }
        }
        for nestedKey in ["data", "vehicle", "vehicleInfo", "carInfo"] {
            if let nested = dictionary[nestedKey] as? [String: Any],
               let value = firstNumber(nested, keys: keys) { return value }
        }
        return nil
    }

    private static func chargingFlag(_ dictionary: [String: Any]) -> Bool {
        for key in ["charging", "isCharging", "chargeStatus", "chargeState"] {
            if let value = dictionary[key] as? Bool { return value }
            if let value = dictionary[key] as? NSNumber { return value.intValue != 0 }
            if let value = dictionary[key] as? String {
                return value == "1" || value.lowercased().contains("charg")
            }
        }
        return false
    }

    private func updateVehicleOverlay(soc: Double?, range: Double?, charging: Bool) {
        guard soc != nil || range != nil else { return }
        let size = CGSize(width: 620, height: 150)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            UIColor.black.withAlphaComponent(0.62).setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 30).fill()
            let text = NSMutableAttributedString()
            if let soc {
                text.append(NSAttributedString(string: String(format: "%.0f%%", soc), attributes: [
                    .font: UIFont.systemFont(ofSize: 64, weight: .bold),
                    .foregroundColor: soc < 20 ? UIColor.systemOrange : UIColor.white]))
            }
            if let range {
                if text.length > 0 { text.append(NSAttributedString(string: "   ")) }
                text.append(NSAttributedString(string: String(format: "%.0f km", range), attributes: [
                    .font: UIFont.systemFont(ofSize: 52, weight: .semibold), .foregroundColor: UIColor.white]))
            }
            if charging {
                text.append(NSAttributedString(string: "  充电中", attributes: [
                    .font: UIFont.systemFont(ofSize: 40, weight: .semibold), .foregroundColor: UIColor.systemGreen]))
            }
            text.draw(at: CGPoint(x: 28, y: 38))
        }
        receiver.setBMSOverlay(image.cgImage, configuration: ANTBMSCardConfiguration())
        log("[车况] " + (soc.map { String(format: "电量 %.0f%%", $0) } ?? "")
            + (range.map { String(format: " · 续航 %.0f km", $0) } ?? "") + (charging ? " · 充电中" : ""))
    }

    private func beginAutoStartBackgroundTask() {
        guard autoStartBackgroundTask == .invalid else { return }
        autoStartBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "CarWithin.AutoStart") { [weak self] in
            self?.endAutoStartBackgroundTask()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            self?.endAutoStartBackgroundTask()
        }
    }

    private func endAutoStartBackgroundTask() {
        guard autoStartBackgroundTask != .invalid else { return }
        let task = autoStartBackgroundTask
        autoStartBackgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    @objc private func toggleReceiver() { toggleReceiverImpl(testPatternOverride: nil) }

    private func toggleReceiverImpl(testPatternOverride: Bool?) {
        if let testPatternOverride { pendingTestPatternOverride = testPatternOverride }
        if castPreflightInFlight {
            cancelWiFiPreflight()
            return
        }
        // 等待仪表回来时，用户点按钮 = 取消等待。
        if autoReconnectWaiting, !running, !waitingForNetwork, !autoReconnectStarting {
            cancelAutoReconnectWaiting()
            AutoStartCoordinator.shared.recordManualStop()
            return
        }
        // 用户手动点按钮（不是我们自己的自动重连）时，取消还没执行的自动重连，
        // 否则重连定时器会在用户已经手动启动/停止之后又拉起一次。
        if !restartingAutomatically {
            castAutoRetryTask?.cancel()
            castAutoRetryTask = nil
        }
        if running || waitingForNetwork {
            AutoStartCoordinator.shared.recordManualStop()
            cancelFastHandoffFallback()
            stop()
            return
        }
        // 组合测试的组间空档里用户点了启动：这是想停下测试，不是要起一个正常会话。
        if zeehoTestRunning, zeehoTestGroupIndex == nil {
            cancelZeehoComboTest()
            return
        }
        if outputMode.zeehoProfile != nil {
            let wifiOK = ReceiverConfiguration.wifiIPv4Address() != nil || wifiSSIDLooksInstrument
            let snapshot = VehicleAutoStartManager.shared.snapshot
            let bluetoothOK = snapshot.boundBLEUUID != nil || snapshot.boundClassicUID != nil
            let bluetoothConnected = snapshot.bleConnected || snapshot.classicConnected
            let needsBluetooth = needsBluetoothForCasting
            let automatic = performingAutoStart || autoReconnectStarting
            // 手动启动只要求仪表 Wi-Fi；自动启动/自动重连才走蓝牙门禁。
            let bluetoothBlocked = automatic && needsBluetooth && (!bluetoothOK || !bluetoothConnected)
            if !wifiOK || bluetoothBlocked {
                var missing: [String] = []
                if !wifiOK { missing.append(CWL("仪表 Wi-Fi 未连接")) }
                if bluetoothBlocked {
                    if !bluetoothOK { missing.append(CWL("自动功能需要绑定仪表蓝牙绑定")) }
                    else { missing.append(CWL("自动功能需要仪表蓝牙已连接")) }
                    log(CWL("[RC] 自动启动被蓝牙门禁挡住：{1}", [missing.joined(separator: "，")]))
                }
                alert(CWL("请检查连接状态"), missing.joined(separator: "\n") + "\n\n" + CWL("只投屏可以只连仪表 Wi-Fi；自动重连/自动唤醒才必须连接蓝牙。"))
                refreshOverview()
                return
            }
            if !automatic, needsBluetooth, !bluetoothConnected {
                log(CWL("提示：仪表蓝牙未连接，本次投屏的自动重连/自动唤醒暂不可用"))
            }
        }
        if !performingAutoStart, !restartingAutomatically, !castPreflightPassed,
           !castPreflightInFlight, !diagnosticSessionActive, waitsForExternalOutput, outputMode.zeehoProfile != nil {
            beginWiFiPreflight()
            return
        }
        if !performingAutoStart {
            AutoStartPolicy.shared.noteManualStart()
        }
        if !restartingAutomatically {
            networkRestartCount = 0
            ae8FallbackActive = false
            didAutoSkip10930 = false
            pendingTestPatternOverride = nil
            // 手动启动：清掉上一次会话的 JPEG 回退标记，避免把上一轮的 JPEG 带进这次。
            didTryJPEGFallback = false
            castJPEGFallbackPending = false
            if outputMode == .zeehoAdaptive, zeehoTestGroupIndex == nil {
                zeehoAdaptiveAttemptIndex = savedZeehoAdaptiveComboIndex() ?? 0
            }
            // 手动启动：允许重新做一次源画布自动匹配（匹配尺寸保留，切换到的目标一致时不会重启）。
            zeehoAdaptiveAutoMatched = false
        }
        clearStartupHint()
        updateCheckTask?.cancel()
        view.endEditing(true)
        refreshNetworkAddresses()
        let channel = UInt8(channelField.text ?? "") ?? 36
        guard (1...196).contains(channel) else {
            revealSettings(); statusLabel.text = CWL("兼容信道请输入 1–196，或留空使用默认值 36。"); return
        }
        let outputPort: UInt16?
        let httpsPort: UInt16?
        if outputMode == .browser && videoOutputSwitch.isOn {
            if let error = browserPortError {
                statusLabel.text = error
                revealSettings(output: true)
                return
            }
            outputPort = browserPort
            httpsPort = secureBrowserPort
        } else if outputMode == .airPlay {
            guard let browserPort else {
                revealSettings(output: true)
                return
            }
            outputPort = browserPort
            httpsPort = nil
        } else {
            outputPort = nil
            httpsPort = nil
        }
        let requiresWiFiCredentials = needsNetworkDetails
        guard !requiresWiFiCredentials || openNetworkSwitch.isOn || !(passwordField.text ?? "").isEmpty else {
            statusLabel.text = CWL("请输入 Wi-Fi 密码；开放网络请选择“无密码”。")
            revealSettings(wifi: true); return
        }
        let password = !requiresWiFiCredentials || openNetworkSwitch.isOn ? "" : (passwordField.text ?? "")
        // 提醒：预设勾了「无密码」但仪表热点可能有密码 —— CarPlay 会连不上，表现为有界面、没画面。
        if requiresWiFiCredentials, openNetworkSwitch.isOn, !(ssidField.text ?? "").isEmpty {
            log(CWL("提示：当前 Wi-Fi 预设标记为「无密码」。如果仪表热点其实有密码，CarPlay 会连不上（有界面但没画面），请到 Wi-Fi 设置里填上密码。"))
        }
        if modeControl.selectedSegmentIndex == 2 {
            guard let identity, let target = remoteTarget else {
                statusLabel.text = CWL("请先选择 iPad 接收端，并确保两台设备位于同一 Wi-Fi。"); return
            }
            let config = ReceiverConfiguration(name: target.name, address: target.address,
                ssid: ssidField.text ?? "", password: password, port: target.port,
                wifiChannel: channel, audioEnabled: false, videoOutputPort: nil, deviceID: target.deviceID)
            do { try config.validate(requiresLocalAddress: false) } catch {
                revealSettings(); statusLabel.text = error.localizedDescription; return
            }
            guard saveSettings(config) else { return }
            if keepAliveSwitch.isOn, !diagnosticSessionActive { keepAlive.start() }
        if locationKeepAliveSwitch.isOn { locationKeepAlive.start() }
            prepareOutputGate()
        ProtocolTrace.shared.beginSession("车型：\(outputMode.title) / 本机 \(ReceiverConfiguration.wifiIPv4Address() ?? "-") / 仪表 \(usesAutomaticZeehoAddress ? "自动查找" : (activeZeehoAddressField.text ?? "-")) / Wi-Fi \(WiFiPresetStore.selected()?.ssid ?? "-")")
            view.endEditing(true); running = true; modeControl.isEnabled = false; setEditing(false)
            antBMS.recordingVehicleName = headUnitOutput.selectedTitle
            antBMS.setReceiving(true)
            receiverPicker.isEnabled = false; receiverBrowser.stop()
            UIApplication.shared.isIdleTimerDisabled = true
            startButton.setTitle(CWL("停止 iPad 连接"), for: .normal)
            log(CWL("正在请求把本机 CarPlay 投送到 {1}（{2}:{3}）", [String(describing: target.name), String(describing: target.address), String(describing: target.port)]))
            sameDevice.start(configuration: config, identity: identity, expectsLocalControl: false)
            return
        }
        if modeControl.selectedSegmentIndex == 1 {
            guard let identity else { return }
            guard let address = localCarPlayAddress else {
                waitForLocalNetwork(waitingForVehicle: false)
                return
            }
            let settlesBrowserNetwork = usesBrowserWiFiStability
            if settlesBrowserNetwork, stableBrowserAddress(address) == nil {
                waitForLocalNetwork(waitingForVehicle: false)
                return
            }
            var config = ReceiverConfiguration(name: nameField.text ?? "CarWithin", address: address,
                ssid: ssidField.text ?? "", password: password, wifiChannel: channel,
                audioEnabled: soundOutput != .phone,
                videoOutputPort: outputPort, secureVideoOutputPort: httpsPort,
                deviceID: diagnosticCarPlayDeviceID)
            if !restartingAutomatically {
                autoRestarts = 0; lightLevel = 0; reportedScreen = nil; primaryViewer = nil
                listenerRetries.removeAll()
            }
            if settlesBrowserNetwork, let changed = browserWiFiStability.lastChange {
                config.retriesLocalSourceAfterWiFiChange = networkRestartCount > 0
                    || ProcessInfo.processInfo.systemUptime - changed < 20
            }
            configureDisplay(&config)
            let useTestPattern = testPatternOverride ?? pendingTestPatternOverride ?? testPatternMode
            // 组合检测期间永远不走测试图：只输出诊断页 9 宫格，旧测试图板不参与。
            config.zeehoTestPattern = diagnosticComboRunning ? false : useTestPattern
            config.zeehoIntro = !useTestPattern && !testingCasting
                && (OpeningAnimationSettings.shouldAnimate || OpeningAnimationSettings.showsWaitingPage)
            config.zeehoIntroStatic = !useTestPattern && !testingCasting
                && OpeningAnimationSettings.showsWaitingPage
            if diagnosticSessionActive || diagnosticComboRunning {
                config.zeehoIntro = false
                config.zeehoIntroStatic = false
            }
            if useTestPattern, let index = zeehoTestGroupIndex, ZeehoAdaptiveCombo.allCases.indices.contains(index) {
                let combo = ZeehoAdaptiveCombo.allCases[index]
                if zeehoTestPhase == .identifying {
                    config.zeehoTestLabel = CWL("识别 · {1}", [combo.title])
                } else {
                    config.zeehoTestLabel = CWL("第 {1}/{2} 轮 · 第 {3}/{4} 组 · {5}", [
                        String(zeehoTestRound + 1), String(Self.zeehoTestRounds),
                        String(index + 1), String(Self.zeehoComboCount), combo.title
                    ])
                }
            }
            testingCasting = useTestPattern
            testPatternMode = false
            do { try config.validate(requiresWiFiCredentials: requiresWiFiCredentials) } catch {
                    log(CWL("无法启动本机 CarPlay：{1}", [String(describing: error.localizedDescription)]))
                revealSettings(); statusLabel.text = error.localizedDescription; return
            }
            liveDisplay = DisplayPlan(width: config.width, height: config.height, fps: config.maxFPS,
                                      codec: config.videoCodec, iconWidthMM: config.widthPhysicalMM)
            updateVideoAspect()
            guard saveSettings(config) else { return }
            sessionHasVehicleButton = CarPlayInfo.vehicleButtonSize(in: config) != nil
            // Activate while foregrounded, before the virtual CarPlay route is selected.
            // Waiting until willResignActive can fail to acquire an audio session on CarAudio.
            if keepAliveSwitch.isOn, !diagnosticSessionActive { keepAlive.start() }
        if locationKeepAliveSwitch.isOn { locationKeepAlive.start() }
            view.endEditing(true)
            prepareOutputGate()
            running = true
            startAE6MemoryMonitorIfNeeded()
        rebuildModelMenu(); modeControl.isEnabled = false; setEditing(false)
            antBMS.recordingVehicleName = headUnitOutput.selectedTitle
            antBMS.setReceiving(true)
            startButton.setTitle(testingCasting ? CWL("停止测试投屏") : CWL("停止 CarPlay"), for: .normal)
            startButton.configuration?.image = UIImage(systemName: "stop.fill")
            statusLabel.text = testingCasting ? CWL("正在测试投屏…") : CWL("正在启动本机 CarPlay…")
            UIApplication.shared.isIdleTimerDisabled = true
            let startupID = UUID()
            localStartupID = startupID
            receiver.onListening = { [weak self] port in
                guard let self, self.running, self.localStartupID == startupID else { return }
                var live = config; live.port = port
                self.controlBrowser.start()
                // 201：诊断里每次重连换一个新的配件连接编号，逼 iPhone 不复用上一次半死的连接。
                let connectionID: String? = self.diagnosticSessionActive ? UUID().uuidString : nil
                self.sameDevice.start(configuration: live, identity: identity, connectionIdentifier: connectionID)
            }
            prepareExternalOutput(configuration: config)
            pendingTestPatternOverride = nil
            log(CWL("[CONFIG] test={1} page={2}", [config.zeehoTestPattern ? "1" : "0", config.zeehoDiagnosticPage != nil ? "1" : "0"]))
            receiver.start(configuration: config, identity: identity, preferredViewer: primaryViewer)
            // 测试投屏不启动 CarPlay，也不需要在启动期间监视 CarPlay 地址切换。
            if !testingCasting { watchStartupAddress(address) }
            return
        }
        guard let identity else { return }
        let addresses = ReceiverConfiguration.localIPv4Addresses()
        if !addresses.contains(ipField.text ?? "") { ipField.text = browserAddress ?? addresses.first }
        var config = ReceiverConfiguration(name: nameField.text ?? "CarWithin", address: ipField.text ?? "",
            ssid: ssidField.text ?? "", password: password, wifiChannel: channel, audioEnabled: soundOutput != .phone,
            videoOutputPort: outputPort, secureVideoOutputPort: httpsPort,
            deviceID: diagnosticCarPlayDeviceID)
        configureDisplay(&config)
        do { try config.validate(requiresWiFiCredentials: needsNetworkDetails) } catch {
            statusLabel.text = error.localizedDescription
            log(CWL("无法启动：{1}", [String(describing: error.localizedDescription)]))
            revealSettings(wifi: config.ssid.isEmpty)
            return
        }
        guard saveSettings(config) else { return }
        sessionHasVehicleButton = CarPlayInfo.vehicleButtonSize(in: config) != nil
        if keepAliveSwitch.isOn { keepAlive.start() }
        if locationKeepAliveSwitch.isOn { locationKeepAlive.start() }
        view.endEditing(true)
        prepareOutputGate()
        running = true; modeControl.isEnabled = false; setEditing(false)
        startAE6MemoryMonitorIfNeeded()
        antBMS.recordingVehicleName = headUnitOutput.selectedTitle
        antBMS.setReceiving(true)
        startButton.setTitle(CWL("停止接收"), for: .normal)
        startButton.configuration?.image = UIImage(systemName: "stop.fill")
        UIApplication.shared.isIdleTimerDisabled = true; statusLabel.text = CWL("正在启动接收服务…")
        receiver.onListening = { [weak self] port in
            guard let self, self.running else { return }
            var live = config; live.port = port
            self.statusLabel.text = CWL("正在等待 iPhone 连接")
            if self.bluetoothSetupSwitch.isOn { self.bluetooth.start(configuration: live) }
        }
        prepareExternalOutput(configuration: config)
        pendingTestPatternOverride = nil
        log(CWL("[CONFIG] test={1} page={2}", [config.zeehoTestPattern ? "1" : "0", config.zeehoDiagnosticPage != nil ? "1" : "0"]))
        receiver.start(configuration: config, identity: identity)
    }

    private var localCarPlayAddress: String? {
        return outputMode.usesInstrumentWiFi ? ReceiverConfiguration.wifiIPv4Address() : browserAddress
    }

    private func refreshNetworkAddresses() {
        refreshBrowserAddressLabels()
    }

    private var usesBrowserWiFiStability: Bool {
        outputMode == .browser && UIDevice.current.userInterfaceIdiom == .phone
    }

    private func stableBrowserAddress(_ address: String?) -> String? {
        browserWiFiStability.stableAddress(address, now: ProcessInfo.processInfo.systemUptime)
    }

    private func waitForLocalNetwork(waitingForVehicle: Bool) {
        waitingForNetwork = true
        modeControl.isEnabled = false
        setEditing(false)
        startButton.setTitle(CWL("取消连接"), for: .normal)
        statusLabel.text = waitingForVehicle
            ? CWL("正在连接车辆。请在系统设置加入仪表 Wi-Fi。")
            : CWL("正在等待 Wi-Fi 分配 IP 地址…")
        networkStartupTask?.cancel()
        let gate = WiFiStartup(now: ProcessInfo.processInfo.systemUptime, vehicle: waitingForVehicle)
        networkAttempt = gate
        let resuming = restartingAutomatically
        networkStartupTask = Task { [weak self] in
            var lastHint = ""
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self, self.networkAttempt === gate, self.waitingForNetwork else { return }
                let active = UIApplication.shared.applicationState == .active
                let address = self.localCarPlayAddress
                let settled = self.usesBrowserWiFiStability ? self.stableBrowserAddress(address) : address
                let step = gate.sample(now: ProcessInfo.processInfo.systemUptime, active: active, address: settled)
                if step == .finished { return }
                if step == .ready {
                    self.networkAttempt = nil
                    self.waitingForNetwork = false
                    self.modeControl.isEnabled = true
                    self.setEditing(true)
                    self.startButton.setTitle(CWL("启动本机 CarPlay"), for: .normal)
                    self.restartingAutomatically = resuming
                    self.log(CWL("Wi-Fi 地址已稳定，继续启动"))
                    self.toggleReceiver()
                    self.restartingAutomatically = false
                    return
                }
                guard active || step == .expired else { continue }
                let linkLocal = ReceiverConfiguration.localIPv4Addresses(interface: "en0", includeLinkLocal: true)
                    .contains { $0.hasPrefix("169.254.") }
                let hint: String
                if address != nil {
                    hint = CWL("正在确认 Wi-Fi 地址是否稳定…")
                } else if linkLocal {
                    hint = CWL("Wi-Fi 只有 169.254 本地地址，正在等待分配可用 IP。")
                } else if self.wifiPathMonitor.currentPath.status == .satisfied {
                    hint = CWL("已连上 Wi-Fi，正在等待分配 IPv4 地址。")
                } else {
                    hint = CWL("请加入目标 Wi-Fi，返回后将自动继续。")
                }
                if step == .expired {
                    self.stop()
                    self.statusLabel.text = linkLocal && address == nil
                        ? CWL("Wi-Fi 仍只有 169.254 地址。请重连热点，检查 DHCP 后重试。")
                        : CWL("等待 Wi-Fi 超时，请确认网络和 IPv4 地址后重新启动。")
                    self.log(self.statusLabel.text ?? "")
                    return
                }
                if lastHint != hint {
                    self.statusLabel.text = hint
                    self.log(hint)
                    lastHint = hint
                }
            }
        }
    }

    private func watchStartupAddress(_ initialAddress: String) {
        networkStartupTask?.cancel()
        networkAttempt = nil
        guard networkRestartCount < 2 else { return }
        let gate = WiFiStartup(now: ProcessInfo.processInfo.systemUptime, vehicle: false, monitoring: initialAddress)
        networkAttempt = gate
        networkStartupTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self, self.networkAttempt === gate,
                      self.running, !self.displayedVideo else { return }
                self.refreshNetworkAddresses()
                let address = self.localCarPlayAddress
                let settled = self.usesBrowserWiFiStability ? self.stableBrowserAddress(address) : address
                let canRestart = (address == nil || settled != nil) && UIApplication.shared.applicationState == .active
                switch gate.sample(now: ProcessInfo.processInfo.systemUptime, active: canRestart, address: address) {
                case .wait: continue
                case .expired, .finished: self.networkAttempt = nil; return
                case .ready: break
                }
                self.networkRestartCount += 1
                self.log(CWL("启动期间 Wi-Fi 已切换或恢复，使用当前地址重新连接 CarPlay"))
                self.stop(keepVehicleNavigation: true)
                self.restartingAutomatically = true
                self.toggleReceiver()
                self.restartingAutomatically = false
                return
            }
        }
    }

    private func stop(keepVehicleNavigation: Bool = false, preservingBackgroundAudio: Bool = false) {
        noteCastFlow(castFlow.stop(reason: CWL("停止投屏")))
        handlebarVolume.stop()
        castPreflightTimer?.invalidate()
        castPreflightTimer = nil
        castAutoRetryTask?.cancel()
        castAutoRetryTask = nil
        castRetryText = nil
        if !autoStoppingForLinkLoss {
            autoReconnectWaiting = false
            autoReconnectStarting = false
            autoReconnectRetry?.cancel(); autoReconnectRetry = nil
            autoReconnectSettleTask?.cancel(); autoReconnectSettleTask = nil
            autoReconnectExhaustedLogged = false
        }
        carPlayMissingShown = false
        stopVehicleStatusPolling()
        stopBLEDiagnostics()
        // BLE 唤醒连接在投屏结束时释放，并把仪表蓝牙交还自动启动。
        if zeehoBleWake != nil {
            zeehoBleWake?.stop()
            zeehoBleWake = nil
            VehicleAutoStartManager.shared.resumeAfterWake()
        }
        if castPreflightInFlight {
            castPreflightInFlight = false
            castPreflightPassed = false
            pendingTestPatternOverride = nil
            didAutoSkip10930 = false
            healTroubleTimes.removeAll()
            lastHealAt = 0
            castPreflightStartedAt = nil
        }
        testingCasting = false
        testPatternMode = false
        // 正在某一组测试时被外部停止（用户点「停止测试投屏」、进后台等）：整个组合测试到此为止。
        // 组与组之间的 stop() 会先把 zeehoTestGroupIndex 置空，不会误伤。
        if zeehoTestRunning, zeehoTestGroupIndex != nil {
            zeehoTestRunning = false
            zeehoTestPhase = .idle
            zeehoTestGroupIndex = nil
            cancelZeehoTestTimers()
            clearZeehoTestLock()
            log(CWL("测试投屏已停止"))
        }
        ReceiverConfiguration.zeehoJPEGSessionOverride = nil
        if !keepVehicleNavigation {
            antBMS.setReceiving(false)
        }
        localStartupID = nil
        networkStartupTask?.cancel()
        networkStartupTask = nil
        networkAttempt = nil
        browserWiFiStability.invalidate()
        waitingForNetwork = false
        clearStartupHint()
        airPlayReady = false
        airPlayItemObservation = nil
        airPlayRouteObservation = nil
        airPlayTimeObservation = nil
        airPlayHealthTimer?.invalidate(); airPlayHealthTimer = nil
        airPlayLastVideoAt = nil; airPlayWaitingSince = nil
        airPlaySourceWasStale = false
        airPlayPlayer?.pause()
        airPlayPlayer?.replaceCurrentItem(with: nil)
        airPlayPlayer?.allowsExternalPlayback = false
        airPlayPlayer = nil
        airPlayStreamID = nil; airPlayStreamURL = nil
        airPlayRetryButton.isHidden = true
        updateAirPlayStatus(CWL("等待启动 CarPlay。"))
        updateCarLifeStatus(CWL("等待启动 CarPlay。"))
        running = false
        stopAE6MemoryMonitor()
        rebuildModelMenu()
        sessionHasVehicleButton = false
        screenAdaptation?.cancel(); screenAdaptation = nil
        reportedScreen = nil; primaryViewer = nil; pendingRestartReason = nil
        pictureInPicture.stop()
        if !preservingBackgroundAudio { keepAlive.stop() }
        locationKeepAlive.stop(); skippedLocalVideo = false
        hideFullscreen(); videoActions.isHidden = true
        displayedVideo = false; didRequestImmediatePiP = false
        castTimeoutTask?.cancel()
        castTimeoutTask = nil
        handshakeWatchdog?.cancel()
        handshakeWatchdog = nil
        castStartedAt = nil
        if case .failed = castPhase {
            // 保留失败状态，直到用户重新启动。
        } else {
            castPhase = .idle
        }
        currentZeehoFPS = nil
        currentZeehoBitrateBps = nil
        homePreviewCaption.isHidden = !showsUnifiedHome
        refreshHomeHeaderAndButtons()
        refreshInlinePreview()
        videoSurface.reset(); inlineVideoContainer.isHidden = !showsUnifiedHome
        homePreviewPlaceholder.isHidden = false
        idlePreviewImageView.isHidden = false
        receiver.onListening = nil; bluetooth.stop(); sameDevice.stop(); controlBrowser.stop(); receiver.stop()
        receiverBrowser.stop()
        modeControl.isEnabled = true
        UIApplication.shared.isIdleTimerDisabled = false; setEditing(true)
        modeChanged()
        statusLabel.text = identity == nil ? CWL("需要导入 MFi 身份") : CWL("已停止")
        log(CWL("CarPlay 接收已停止"))
        _ = saveLogFile()
    }

    private func clearStartupHint() {
        startupHintTask?.cancel()
        startupHintTask = nil
        startupHintGeneration = UUID()
        startupHint.text = nil
        startupHint.isHidden = true
    }

    private func scheduleStartupHint() {
        guard modeControl.selectedSegmentIndex == 1, startupHintTask == nil else { return }
        let generation = startupHintGeneration
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.startupHintGeneration == generation, self.running,
                  !self.displayedVideo, self.modeControl.selectedSegmentIndex == 1 else { return }
            self.startupHint.text = CWL("连接较久时，可尝试在系统设置中关闭再打开 Wi-Fi。当前仍在继续连接。")
            self.startupHint.isHidden = false
        }
        startupHintTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: task)
    }
    @objc private func zeehoExperimentChanged() {
        let defaults = UserDefaults.standard
        defaults.set(zeehoExpAckMediaSwitch.isOn, forKey: "zeehoExpAckMedia")
        defaults.set(zeehoExpSingleStartSwitch.isOn, forKey: "zeehoExpSingleStart")
        defaults.set(zeehoExpAE8CanvasSwitch.isOn, forKey: "zeehoExpAE8Canvas720")
        defaults.set(ae8FallbackSwitch.isOn, forKey: "ae8FallbackChannel")
        defaults.set(zeehoExpPhoneScreenSwitch.isOn, forKey: "zeehoExpPhoneScreenDisplay")
        defaults.set(zeehoExpNoExSwitch.isOn, forKey: "zeehoExpNoSupportFunctionEx")
        log(CWL("[EXP] AE8-显示用手机屏={1} 不带能力扩展={2}",
                [onOffText(zeehoExpPhoneScreenSwitch.isOn), onOffText(zeehoExpNoExSwitch.isOn)]))
        log(CWL("[AE8-5] 备用通道开关={1}", [onOffText(ae8FallbackSwitch.isOn)]))
        log(CWL("[EXP] 极核实验：ACK={1} 单次开始={2} AE8-720={3}",
                [onOffText(zeehoExpAckMediaSwitch.isOn), onOffText(zeehoExpSingleStartSwitch.isOn),
                 onOffText(zeehoExpAE8CanvasSwitch.isOn)]))
    }

    @objc private func followReportedSizeChanged() {
        UserDefaults.standard.set(followReportedSizeSwitch.isOn, forKey: "zeehoFollowReportedSize")
        log(CWL("[SCREEN] 跟随仪表上报尺寸：{1}", [onOffText(followReportedSizeSwitch.isOn)]))
        refreshOverview()
    }

    /// 1.6.10 实验（默认关）：AE5i/AE5i Pro 用 1024×484 源画布、1024×600 仪表面板。
    @objc private func zeehoAE5iCompactSourceChanged() {
        let enabled = zeehoAE5iCompactSwitch.isOn
        UserDefaults.standard.set(enabled, forKey: Self.zeehoAE5iCompactSourceKey)
        log(CWL("[EXP] AE5i 避开上下系统栏：{1}", [onOffText(enabled)]))
        if !running {
            zeehoAdaptiveSourceSize = zeehoSourcePreset
            refreshOverview()
        }
    }

    /// 1.6.11 实验（默认关）：仅 iOS 16 的本机 CarPlay 可用开机计时对时。
    @objc private func localCarPlayIOS16UptimeChanged() {
        let enabled = localCarPlayIOS16UptimeSwitch.isOn
        UserDefaults.standard.set(enabled, forKey: Self.localCarPlayIOS16UptimeKey)
        log(CWL("[EXP] 本机 CarPlay 对时改用开机计时（仅 iOS 16）：{1}", [onOffText(enabled)]))
    }

    /// 1.6.20 实验（默认关）：16 版系统启动时跟踪完整开头画面，必要时按原时点补要。
    @objc private func localCarPlayIOS16OpeningChanged() {
        let enabled = localCarPlayIOS16OpeningSwitch.isOn
        UserDefaults.standard.set(enabled, forKey: Self.localCarPlayIOS16OpeningKey)
        log(CWL("[EXP] iOS 16 启动补关键画面（仅本机 CarPlay）：{1}", [onOffText(enabled)]))
    }

    /// 1.6.7 实验：诊断重连换车辆身份（默认关，只影响诊断）。
    @objc private func diagnosticFreshIdentityChanged() {
        UserDefaults.standard.set(diagnosticFreshIdentitySwitch.isOn, forKey: "diagnosticFreshIdentity")
        log(CWL("[EXP] 诊断重连换车辆身份：{1}", [onOffText(diagnosticFreshIdentitySwitch.isOn)]))
    }

    /// 1.6.7 实验：诊断里每次重连给一个带随机后缀的车辆身份；正常投屏不变。
    private var diagnosticCarPlayDeviceID: String {
        let base = ReceiverConfiguration.persistentDeviceID()
        guard diagnosticSessionActive,
              UserDefaults.standard.bool(forKey: "diagnosticFreshIdentity") else { return base }
        var parts = base.split(separator: ":").map(String.init)
        guard parts.count == 6 else { return base }
        parts[4] = String(format: "%02X", Int.random(in: 0...255))
        parts[5] = String(format: "%02X", Int.random(in: 0...255))
        let value = parts.joined(separator: ":")
        log(CWL("[EXP] 诊断重连使用车辆身份 {1}", [value]))
        return value
    }

    private func onOffText(_ value: Bool) -> String { value ? CWL("开") : CWL("关") }

    @objc private func handlebarVolumeChanged() {
        refreshHandlebarVolume()
    }

    private func refreshHandlebarVolume() {
        guard running, modeControl.selectedSegmentIndex == 1, outputMode != .zeehoAE6 else {
            handlebarVolume.stop()
            return
        }
        let enabled = UserDefaults.standard.bool(forKey: "handlebarVolumeEnabled")
        let mapping = UserDefaults.standard.integer(forKey: "handlebarVolumeMapping")
        let actions: HandlebarBluetoothControl.Actions = mapping == 2 ? .siriHome : .navigation
        handlebarVolume.update(volume: enabled, actions: actions, restoreVolume: true, host: view)
    }

    @objc private func modeChanged() {
        if UIDevice.current.userInterfaceIdiom == .phone { modeControl.selectedSegmentIndex = 1 }
        UserDefaults.standard.set(modeControl.selectedSegmentIndex, forKey: "connectionMode")
        let local = modeControl.selectedSegmentIndex == 1
        let remote = modeControl.selectedSegmentIndex == 2
        receiverBrowser.stop(); remoteTarget = nil
        receiverPicker.isHidden = !remote
        if remote {
            receiverPicker.menu = nil; receiverPicker.isEnabled = false
            receiverPicker.setTitle(CWL("正在搜索 iPad 接收端…"), for: .normal)
            receiverBrowser.start()
        }
        let title = remote ? CWL("连接到 iPad") : local ? CWL("本机 CarPlay") : CWL("CarPlay 接收屏")
        let headingText = NSMutableAttributedString(string: title)
        if local, let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            headingText.append(NSAttributedString(string: "（\(version)）", attributes: [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold),
                .foregroundColor: UIColor.secondaryLabel
            ]))
        }
        heading.attributedText = headingText
        explanation.text = remote ? CWL("选择一台 iPad，把这台 iPhone 的 CarPlay 投送到它的屏幕。")
            : local && outputMode.zeehoProfile != nil ? CWL("极核专版：确认仪表 Wi-Fi 和蓝牙绑定已连接，再启动投屏。")
            : local ? CWL("无需外接盒子，直接在这台 iPhone 上启动并显示 CarPlay。") : CWL("接收另一台 iPhone 的导航、音乐和触控画面。")
        connectionHelp.text = remote
            ? CWL("让 iPhone 和 iPad 连接同一个 Wi-Fi。")
            : outputMode.zeehoProfile != nil
            ? CWL("主界面四行状态先看红/绿：Wi-Fi/蓝牙未连接时不会启动，下面会提示缺哪一项。")
            : local ? CWL("先在系统设置连接 Wi-Fi，再在 CarWithin 选择对应预设。")
            : CWL("先启动此接收屏，再从另一台 iPhone 发起连接。")
        refreshNetworkSummary()
        refreshVideoOutputSummary()
        startButton.isEnabled = identity != nil
        startButton.configuration?.image = UIImage(systemName: "play.fill")
        startButton.setTitle(remote ? CWL("连接到 iPad") : local ? CWL("启动本机 CarPlay") : CWL("启动 CarPlay 接收屏"), for: .normal)
        statusLabel.text = identity == nil ? CWL("需要导入 MFi 身份") : remote ? CWL("请选择接收端") : CWL("准备就绪")
        refreshCurrentNetwork(requestPermission: false)
    }
    private func setEditing(_ value: Bool) {
        [nameField, ipField, ssidField, passwordField, channelField, videoOutputPortField, secureVideoOutputPortField].forEach { $0.isEnabled = value }
        openNetworkSwitch.isEnabled = value
        videoOutputSwitch.isEnabled = value && outputMode == .browser
        orientationControl.isEnabled = value
        resolutionControl.isEnabled = value
        aspectRatioControl.isEnabled = value
        frameRateControl.isEnabled = value
        codecControl.isEnabled = value
        [sizeModeControl, iconSizeControl, performanceControl].forEach { $0.isEnabled = value }
        [autoRestartSwitch, showTouchesSwitch, carButtonSwitch].forEach { $0.isEnabled = value }
        driveControl.isEnabled = value
        bluetoothSetupSwitch.isEnabled = value
        transportProbeButton.isEnabled = value
        headUnitOutput.isEnabled = value
        zeehoAddressField.isEnabled = value
        zeehoSEPlusAddressField.isEnabled = value
        zeehoSEPlusAutomaticSwitch.isEnabled = value
        zeeho62AutomaticSwitch.isEnabled = value
        zeehoSEPlusFrameRateControl.isEnabled = value
        zeehoSEPlusCanvasControl.isEnabled = value
        cfmotoBitrateControl.isEnabled = value
        cfmotoEncodeProfileControl.isEnabled = value
        zeehoSEPlusBitrateControl.isEnabled = value
        zeehoSEPlusEncodeProfileControl.isEnabled = value
        zeehoSEPlusVideoModeControl.isEnabled = value
        motorcycleAddressField.isEnabled = value
        eryaVideoPortField.isEnabled = value; eryaControlPortField.isEnabled = value
        zeehoAE4iFrameRateControl.isEnabled = value
        zeehoAE4iBitrateControl.isEnabled = value
        zeehoAE4iEncodeProfileControl.isEnabled = value
        cfmotoAddressField.isEnabled = value
        ninebotAddressField.isEnabled = value
        ninebot43AddressField.isEnabled = value
        tailingAddressField.isEnabled = value
        carLifeAddressField.isEnabled = value
    }
    @objc private func willResignActive() {
        networkAttempt?.pause()
        guard running else { return }
        // Normally already running; retry if foreground activation failed.
        if keepAliveSwitch.isOn { keepAlive.start() }
        if locationKeepAliveSwitch.isOn { locationKeepAlive.start() }
        if pausesLocalPreviewWhenInactive {
            if backgroundSurvivalMode == .pictureInPicture {
                // 画中画保活：保留 2 FPS 本地预览，让系统把 App 当「正在播放视频」保住。
                videoSurface.previewFrameRate = 2
                pictureInPicture.setAutomatic(true)
                pictureInPicture.awaitAutomaticStart()
                log(CWL("极核仪表继续输出；后台保活方式=画中画（本地预览降到 2 FPS）"))
                return
            }
            receiver.setLocalVideoEnabled(false)
            skippedLocalVideo = true
            pictureInPicture.stop()
            videoSurface.suspendForExternalOutput()
            log("极核仪表继续输出，手机预览已暂停；启用 BMS 卡片时使用兼容转码")
            return
        }
        pictureInPicture.awaitAutomaticStart()
    }
    @objc private func becameActive() {
        videoSurface.previewFrameRate = nil
        lastActiveAt = Date()
        _ = stableBrowserAddress(browserAddress)
        refreshNetworkAddresses()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.checkForUpdates(manual: false)
        }
        pictureInPicture.returnedToForeground()
        receiver.setLocalVideoEnabled(true)
        if running { UIApplication.shared.isIdleTimerDisabled = true }
        resumeLocalVideo()
        pictureInPicture.sourceMayBeReady()
        if running, keepAliveSwitch.isOn { keepAlive.start() }
        if let reason = pendingRestartReason {
            pendingRestartReason = nil
            restartCarPlay(reason: reason, forPerformance: true)
        } else {
            scheduleScreenAdaptation()
        }
    }
    @objc private func pictureInPictureTimingChanged() {
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex, forKey: "pictureInPictureTiming")
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex != 0, forKey: "pictureInPictureEnabled")
        didRequestImmediatePiP = false
        pictureInPicture.cancelPendingStart()
        updatePictureInPicturePolicy()
    }

    private func updatePictureInPicturePolicy() {
        if outputMode == .zeehoSEPlus {
            pictureInPicture.setAutomatic(false)
            return
        }
        let timing = pictureInPictureTiming.selectedSegmentIndex
        pictureInPicture.setAutomatic(running && displayedVideo && timing != 0)
        guard running, displayedVideo, timing == 2, !didRequestImmediatePiP,
              presentedViewController == nil else { return }
        didRequestImmediatePiP = true
        _ = pictureInPicture.start()
    }

    // MARK: Follow the head unit

    private func browserReportedDisplay(_ display: BrowserDisplay?, viewerID: UUID?) {
        guard running else { return }
        reportedScreen = display.map(CarScreenStore.record)
        primaryViewer = viewerID
        refreshScreenMenu()
        scheduleScreenAdaptation()
    }

    private func scheduleScreenAdaptation() {
        screenAdaptation?.cancel(); screenAdaptation = nil
        guard running, reportedScreen != nil, modeControl.selectedSegmentIndex == 1 else { return }
        // Refresh rate and viewport reports can arrive separately. Apply the settled plan once.
        let work = DispatchWorkItem { [weak self] in self?.adaptToPrimaryScreen() }
        screenAdaptation = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func adaptToPrimaryScreen() {
        guard running, UIApplication.shared.applicationState == .active,
              let screen = reportedScreen, let live = liveDisplay else { return }
        let wanted = planDisplay(for: screen)
        // Ignore differences under 4 %: rounding, or a browser bar appearing.
        func near(_ a: Int, _ b: Int) -> Bool { abs(a - b) * 25 <= max(a, b) }
        let sizeChanged = !(near(wanted.width, live.width) && near(wanted.height, live.height))
        var changes: [String] = []
        if sizeChanged { changes.append("\(live.width)×\(live.height) → \(wanted.width)×\(wanted.height)") }
        if wanted.fps != live.fps { changes.append("\(live.fps) → \(wanted.fps) FPS") }
        if wanted.codec != live.codec { changes.append("\(live.codec.displayName) → \(wanted.codec.displayName)") }
        if wanted.iconWidthMM != live.iconWidthMM { changes.append(CWL("图标大小")) }
        guard !changes.isEmpty else { return }
        restartCarPlay(reason: CWL("跟随主接收屏幕（{1}）", [String(describing: changes.joined(separator: "，"))]))
    }
    private func browserStruggling(peer: String, reason: String) {
        log(CWL("浏览器 {1} 持续卡顿（{2}）", [String(describing: peer), String(describing: reason)]))
        guard autoRestartSwitch.isOn, running, lightLevel < 2 else { return }
        lightLevel += 1
        requestRestart(reason: lightLevel == 1 ? CWL("画面卡顿，改用 30 FPS") : CWL("画面卡顿，改用 720P"))
    }
    private func requestRestart(reason: String) {
        guard autoRestarts < 2 else { log(CWL("本次连接已自动重启 2 次，不再重启：{1}", [String(describing: reason)])); return }
        // Restarting off screen would drop the background keep-alive; wait until the app is back.
        guard UIApplication.shared.applicationState == .active else {
            pendingRestartReason = reason; log(CWL("回到 CarWithin 后重启：{1}", [String(describing: reason)])); return
        }
        restartCarPlay(reason: reason, forPerformance: true)
    }
    private func restartCarPlay(reason: String, forPerformance: Bool = false, preservingBackgroundAudio: Bool = false) {
        guard running, modeControl.selectedSegmentIndex == 1 else { return }
        if forPerformance {
            guard autoRestarts < 2 else { return }
            autoRestarts += 1
        }
        log(CWL("自动重启 CarPlay：{1}", [String(describing: reason)]))
        let keepScreen = reportedScreen, keepViewer = primaryViewer, level = lightLevel, count = autoRestarts
        stop(preservingBackgroundAudio: preservingBackgroundAudio)
        statusLabel.text = CWL("正在按新的画面设置重启 CarPlay…")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, !self.running else { return }
            self.reportedScreen = keepScreen; self.primaryViewer = keepViewer
            self.lightLevel = level; self.autoRestarts = count
            self.restartingAutomatically = true
            self.toggleReceiver()
            self.restartingAutomatically = false
        }
    }

    /// The car button on the CarPlay home screen: 120 px, a white car on the app's blue.
    private static let carButtonIcon: Data? = {
        let size = CGSize(width: 120, height: 120)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            let colors = [UIColor(red: 0.18, green: 0.55, blue: 1, alpha: 1).cgColor, UIColor(red: 0.04, green: 0.32, blue: 0.86, alpha: 1).cgColor]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
            let symbol = UIImage(systemName: "car.side.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 58, weight: .semibold))?
                .withTintColor(.white, renderingMode: .alwaysOriginal)
            if let symbol {
                symbol.draw(in: CGRect(x: (size.width - symbol.size.width) / 2, y: (size.height - symbol.size.height) / 2,
                                       width: symbol.size.width, height: symbol.size.height))
            }
        }
        return image.pngData()
    }()
    private func resumeLocalVideo() {
        guard running else { return }
        videoSurface.resumeAfterBackground(skippedFrames: skippedLocalVideo)
        skippedLocalVideo = false
    }
    @objc private func foregrounded() {
        receiver.monitorBackgroundVideo(false)
        refreshNetworkAddresses()
        guard running else {
            if autoReconnectWaiting, !waitingForNetwork {
                attemptAutoReconnect(reason: CWL("回前台"))
            }
            if !waitingForNetwork { modeChanged() }
            return
        }
        // Light/dark changes were ignored while off screen; send the current state once.
        DispatchQueue.main.async { [weak self] in self?.applyAppearance() }
        // 1.5.8：回前台时若仪表已经很久没有拉帧（熄屏/关机），立刻只重连 PXC。
        if outputMode.zeehoProfile != nil, !testingCasting, !zeehoTestRunning {
            // 先补发一次开始投屏（把停在主页的仪表拉回投屏页），再按拉帧停滞决定是否重连。
            receiver.reassertZeeho(reason: CWL("回前台"))
            receiver.nudgeZeehoIfStale(threshold: 10)
        }
    }
    @objc private func backgrounded() {
        updateCheckTask?.cancel()
        receiverBrowser.stop()
        // 测试投屏需要前台逐组推进；进后台直接结束，避免 40 秒里空转。
        if zeehoTestRunning { cancelZeehoComboTest() }
        guard running else { return }
        // willResignActive 有时还没把静音保持拉起来；进后台前再试一次，失败就让系统决定能否继续。
        if keepAliveSwitch.isOn, !diagnosticSessionActive {
            let wasRunning = keepAlive.isRunning
            let playing = keepAlive.start()
            if !wasRunning && playing { log(CWL("后台保持在进入后台时重试成功")) }
            if wasRunning && !playing { log(CWL("后台保持暂时中断，等待音频会话恢复，电池轮询和投屏可能暂停")) }
        }
        if canRunInBackground {
            receiver.monitorBackgroundVideo(true)
            if keepAlive.isPlaying { log(CWL("App 已进入后台，CarPlay 继续运行")) }
            else if pictureInPicture.canKeepSessionInBackground { log(CWL("App 已进入后台，由画中画保持运行")) }
            // 1.5.73：显式标记后台保留编码，日志/协议抓包继续记录，回前台时间线能接上。
            log(CWL("后台保留编码：编码与协议日志继续记录"))
        } else {
            log(CWL("App 已进入后台且没有画中画或后台保持，iOS 会挂起 App，已停止 CarPlay"))
            stop()
        }
    }
    @objc private func copyLog() { UIPasteboard.general.string = lines.joined(separator: "\n") }
    private static let playbackPriorityKeys: [String] = [
        "正在投屏", "首帧", "编码", "黑帧", "关键帧", "回连", "媒体配置", "开始投屏", "超时", "失败"
    ]

    /// 1.5.81：车型固化标注用——车型在固定尺寸表里就是「已固化」，否则「自适应」。
    func zeehoVariantFixedSize(_ name: String) -> Bool {
        Self.zeehoYearVariantSizes[name] != nil
    }

    // MARK: - 1.5.85 车型识别增强（按 HUName 记忆尺寸 / 待确认表）

    private var lastZeehoHUName: String?
    /// 1.5.87：仪表 HUID（第二依据 + 诊断包记录）。
    private var lastZeehoHUID: String?
    private static let zeehoSizeByHUNameKey = "zeehoSizeByHUName"
    private static let zeehoPendingHUNamesKey = "zeehoPendingHUNames"

    private static func rememberedSize(for huName: String) -> InstrumentFrameSize? {
        guard let dict = UserDefaults.standard.dictionary(forKey: zeehoSizeByHUNameKey) as? [String: String],
              let text = dict[huName] else { return nil }
        return parseFrameSize(text)
    }

    /// 同一块表下次连上直接命中上次尺寸（等于自动固化）。
    private func rememberSizeForCurrentHUName(_ size: InstrumentFrameSize) {
        guard let name = lastZeehoHUName else { return }
        var dict = (UserDefaults.standard.dictionary(forKey: Self.zeehoSizeByHUNameKey) as? [String: String]) ?? [:]
        dict[name] = size.description
        UserDefaults.standard.set(dict, forKey: Self.zeehoSizeByHUNameKey)
    }

    /// 未上白名单的极核名字进「待确认表」，攒够实车包后转固化。
    private func recordPendingHUNameIfNeeded(_ name: String, huid: String? = nil) {
        let known = ["ZEEHO-220500", "ZEEHO-1953e4", "ZEEHO-d53115"]
        guard name.range(of: "^(ZEEHO-[A-Fa-f0-9]{6}|CFDL[0-9]{2}-[A-Fa-f0-9]{4})$", options: .regularExpression) != nil,
              !known.contains(name) else { return }
        var list = (UserDefaults.standard.array(forKey: Self.zeehoPendingHUNamesKey) as? [String]) ?? []
        let entry = huid.map { "\(name)  HUID=\($0)" } ?? name
        guard !list.contains(where: { $0.hasPrefix(name) }) else { return }
        list.append(entry)
        if list.count > 30 { list.removeFirst(list.count - 30) }
        UserDefaults.standard.set(list, forKey: Self.zeehoPendingHUNamesKey)
        log(CWL("[车型] 新增未识别仪表 ") + entry)
    }

    /// 1.5.87：未识别仪表列表（手动诊断页查看）。
    func pendingZeehoHUNameText() -> String {
        let list = (UserDefaults.standard.array(forKey: Self.zeehoPendingHUNamesKey) as? [String]) ?? []
        guard !list.isEmpty else { return CWL("暂无。出现新仪表名字时会自动记录在这里。") }
        return list.joined(separator: "\n")
    }

    /// 1.5.81：断线重连后保底（每次启动只做一次）：补关键帧并再触发拉帧。
    private var didReconnectCarPlayHint = false

    private func log(_ message: String) {
        let timestamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        lines.append("\(timestamp)  \(message)"); if lines.count > 5000 { lines.removeFirst(lines.count - 5000) }
        StructuredEventLog.shared.record("app.log", ["message": message])
        if logView.window != nil {
            logView.text = lines.joined(separator: "\n")
            if !logView.text.isEmpty { logView.scrollRangeToVisible(NSRange(location: logView.text.utf16.count - 1, length: 1)) }
        }
        LocalDiagnosticLog.append("\(timestamp)  \(message)")
        // 1.5.72：播放/编码主线优先收录进抓包；能力/配置回执打标记供诊断步判定。
        if Self.playbackPriorityKeys.contains(where: { message.contains($0) }) {
            ProtocolTrace.shared.recordPriority(message)
        }
        if message.contains("会话能力 0x00010020") { diagnosticCapabilitySeen = true }
        if message.contains("FTP 配置通知 0x103a0") { diagnosticConfigSeen = true }
        // 1.5.76：断线自愈信号采集（只收会话失效类，普通日志不触发）。
        if message.contains("编码器会话失效") || message.contains("解码连续失败") || message.contains("仪表会话已关闭") {
            let now = ProcessInfo.processInfo.systemUptime
            healTroubleTimes.append(now)
            healTroubleTimes.removeAll { now - $0 > 30 }
            if healTroubleTimes.count >= 3, running, !testingCasting, !zeehoTestRunning, now - lastHealAt > 60 {
                lastHealAt = now
                healTroubleTimes.removeAll()
                performZeehoSelfHeal()
            }
        }
        if diagnosticKeyListenActive,
           message.contains("0x10350") || message.contains("媒体按键 0x20") || message.contains("极核按键") {
            if diagnosticKeySamples.count < 40 { diagnosticKeySamples.append(message) }
        }
        // 1.5.85：记下仪表名字——按名字记忆尺寸（自动固化）并登记待确认表。
        if message.contains("仪表报告 HUName="),
           let namePart = message.components(separatedBy: "HUName=").last,
           let rawName = namePart.components(separatedBy: "，").first,
           !rawName.isEmpty {
            // 日志里名字带 debugDescription 的引号，去掉再匹配。
            let name = rawName.replacingOccurrences(of: "\"", with: "").trimmingCharacters(in: .whitespaces)
            lastZeehoHUName = name
            // 1.5.87：HUID 作为第二依据（HUName 缺失/重复时用前缀匹配）。
            if let huidPart = message.components(separatedBy: "HUID=").dropFirst().first,
               let rawHuid = huidPart.components(separatedBy: "，").first {
                let huid = rawHuid.replacingOccurrences(of: "\"", with: "").trimmingCharacters(in: .whitespaces)
                if !huid.isEmpty { lastZeehoHUID = huid }
            }
            recordPendingHUNameIfNeeded(name, huid: lastZeehoHUID)
            // 1.6.1：诊断降档期间不要用「记忆尺寸」顶掉强制尺寸，否则降档会被立刻覆盖。
            if outputMode == .zeehoAdaptive, zeehoForcedSourceSize == nil, let saved = Self.rememberedSize(for: name) {
                zeehoAdaptiveSourceSize = saved
                log(CWL("[车型] 按 HUName 记忆尺寸：") + name + " → " + saved.description)
            }
        }
        // 一键诊断头部要能看到“本次启动第几次才连上/是否连续失败”。
        if message.contains(CWL("次尝试连上仪表")) || message.contains(CWL("次连接成功")) || message.contains(CWL("已自动重连")) {
            castAttemptSummary = message
            if message.contains(CWL("已自动重连")), !didReconnectCarPlayHint {
                didReconnectCarPlayHint = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                    guard let self, self.running else { return }
                    self.log(CWL("[RECON] 重连后保底：补关键帧并再次触发拉帧"))
                    self.receiver.requestKeyFrame(reason: CWL("重连保底"))
                    self.receiver.nudgeZeehoIfStale(threshold: 0)
                }
            }
        }
        if message.contains(CWL("极核首帧已发送")) { diagnosticFirstFrameSentAt = diagnosticFirstFrameSentAt ?? Date() }
        if message.contains("-12903") || message.contains("-12905") {
            diagnosticCodecErrorSeen = true
            diagnosticCodecErrorCount += 1
        }
        if message.contains(CWL("媒体协商完成")), zeehoTestGroupIndex == nil, !zeehoTestRunning { scheduleNegotiationWatchdog() }
        detectMeterInfo(message)
        if let range = message.range(of: CWL("极核连接失败（原始）：")) {
            let raw = String(message[range.upperBound...])
            // 1.5.7：Session 内部已经在只重连 PXC；普通投屏不再排控制器级自动重启，避免互相打断。
            // 测试投屏仍要在最终失败时交给组合流程收尾。
            let intermediate = message.contains(CWL("重连 PXC"))
            let finalManaged = message.contains(CWL("已自动重连")) && !testingCasting && !zeehoTestRunning
            if !intermediate, !finalManaged { handleZeehoFailure(raw) }
            let summary = zeehoFailureSummary(raw)
            log(CWL("[诊断] ") + summary)
            zeehoStatsLabel.text = CWL("诊断：") + summary
            zeehoStatsLabel.isHidden = false
        }
        NSLog("[CarWithin] %@", message)
    }
}

// MARK: - Settings pages

extension ReceiverViewController {
    /// Initial values and change handlers for every setting control. The controls live on the
    /// settings pages; the rest of this controller reads them directly.
    fileprivate func configureSettingsControls() {
        let brands: [(String, [HeadUnitOutput])] = [
            (CWL("通用"), [.browser, .carLife, .airPlay]),
            (CWL("极核"), [.zeehoAdaptive])
        ]
        headUnitOutput.groups = brands.map { ChoiceMenu.Group(title: $0.0, indices: $0.1.map(\.menuIndex)) }

        zeehoExpAckMediaSwitch.isOn = UserDefaults.standard.bool(forKey: "zeehoExpAckMedia")
        zeehoExpAckMediaSwitch.addTarget(self, action: #selector(zeehoExperimentChanged), for: .valueChanged)
        zeehoExpSingleStartSwitch.isOn = UserDefaults.standard.bool(forKey: "zeehoExpSingleStart")
        zeehoExpSingleStartSwitch.addTarget(self, action: #selector(zeehoExperimentChanged), for: .valueChanged)
        zeehoExpAE8CanvasSwitch.isOn = UserDefaults.standard.bool(forKey: "zeehoExpAE8Canvas720")
        zeehoExpAE8CanvasSwitch.addTarget(self, action: #selector(zeehoExperimentChanged), for: .valueChanged)
        ae8FallbackSwitch.isOn = (UserDefaults.standard.object(forKey: "ae8FallbackChannel") as? Bool) ?? true
        ae8FallbackSwitch.addTarget(self, action: #selector(zeehoExperimentChanged), for: .valueChanged)
        zeehoExpPhoneScreenSwitch.isOn = UserDefaults.standard.bool(forKey: "zeehoExpPhoneScreenDisplay")
        zeehoExpPhoneScreenSwitch.addTarget(self, action: #selector(zeehoExperimentChanged), for: .valueChanged)
        zeehoExpNoExSwitch.isOn = UserDefaults.standard.bool(forKey: "zeehoExpNoSupportFunctionEx")
        zeehoExpNoExSwitch.addTarget(self, action: #selector(zeehoExperimentChanged), for: .valueChanged)
        diagnosticFreshIdentitySwitch.isOn = UserDefaults.standard.bool(forKey: "diagnosticFreshIdentity")
        diagnosticFreshIdentitySwitch.addTarget(self, action: #selector(diagnosticFreshIdentityChanged), for: .valueChanged)
        followReportedSizeSwitch.isOn = (UserDefaults.standard.object(forKey: "zeehoFollowReportedSize") as? Bool) ?? true
        followReportedSizeSwitch.addTarget(self, action: #selector(followReportedSizeChanged), for: .valueChanged)
        zeehoAE5iCompactSwitch.isOn = UserDefaults.standard.bool(forKey: Self.zeehoAE5iCompactSourceKey)
        zeehoAE5iCompactSwitch.addTarget(self, action: #selector(zeehoAE5iCompactSourceChanged), for: .valueChanged)
        localCarPlayIOS16UptimeSwitch.isOn = UserDefaults.standard.bool(forKey: Self.localCarPlayIOS16UptimeKey)
        localCarPlayIOS16UptimeSwitch.addTarget(self, action: #selector(localCarPlayIOS16UptimeChanged), for: .valueChanged)
        localCarPlayIOS16OpeningSwitch.isOn = UserDefaults.standard.bool(forKey: Self.localCarPlayIOS16OpeningKey)
        localCarPlayIOS16OpeningSwitch.addTarget(self, action: #selector(localCarPlayIOS16OpeningChanged), for: .valueChanged)
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: "didApplyDefaultBaselineProfile") {
            // 统一默认编码档位为 Baseline：删掉旧选择，让默认值生效（仍可手动改成 Main）。
            defaults.removeObject(forKey: "zeehoAE4iEncodeProfile")
            defaults.removeObject(forKey: "zeehoSEPlusEncodeProfile")
            defaults.removeObject(forKey: "cfmotoEncodeProfile")
            defaults.set(true, forKey: "didApplyDefaultBaselineProfile")
        }
        if !defaults.bool(forKey: "didApplyDefaultFrameRate25") {
            // 统一默认：未手动设置过的帧率回到 25 FPS（旧协议栈另说，本身固定 25）。
            defaults.removeObject(forKey: "zeehoSEPlusFrameRate")
            defaults.removeObject(forKey: "zeehoAE4iFrameRate")
            defaults.set(true, forKey: "didApplyDefaultFrameRate25")
        }
        if !defaults.bool(forKey: "didApplyAdaptiveFrameRate25") {
            // 1.3.14：全系/二代自适应默认 25 FPS（之后仍可手动改；一代屏旧协议本身固定 25）。
            defaults.removeObject(forKey: "zeehoAE4iFrameRate")
            defaults.set(true, forKey: "didApplyAdaptiveFrameRate25")
        }
        if !defaults.bool(forKey: "didApplyAutoBitrate153") {
            // 1.5.3：极核码率统一推荐自动，清掉旧的 18M 等选择一次；之后仍可手动改。
            defaults.removeObject(forKey: "zeehoAE4iBitrate")
            defaults.removeObject(forKey: "zeehoSEPlusBitrate")
            defaults.set(true, forKey: "didApplyAutoBitrate153")
        }
        if !defaults.bool(forKey: "didApplyLeftHandDefaultV2") {
            defaults.set(false, forKey: "rightHandDrive"); defaults.set(true, forKey: "didApplyLeftHandDefaultV2")
        }
        if !defaults.bool(forKey: "didApplyBrowserDefaultV3") {
            defaults.set(true, forKey: "videoOutputEnabled"); defaults.set(60, forKey: "displayMaxFPS")
            defaults.set(true, forKey: "didApplyBrowserDefaultV3")
        }
        driveControl.selectedSegmentIndex = defaults.bool(forKey: "rightHandDrive") ? 1 : 0
        driveControl.addTarget(self, action: #selector(driveChanged), for: .valueChanged)
        orientationControl.selectedSegmentIndex = defaults.bool(forKey: "portraitDisplay") ? 1 : 0
        orientationControl.addTarget(self, action: #selector(orientationChanged), for: .valueChanged)
        resolutionControl.selectedSegmentIndex = min(ReceiverConfiguration.resolutions.count - 1, max(0,
            defaults.object(forKey: "displayResolutionIndex") as? Int ?? ReceiverConfiguration.defaultResolutionIndex))
        aspectRatioControl.selectedSegmentIndex = ReceiverConfiguration.aspectRatios.firstIndex {
            $0.title == defaults.string(forKey: "displayAspectRatio")
        }.map { $0 + 1 } ?? 0
        sizeModeControl.selectedSegmentIndex = defaults.object(forKey: "displaySizeMode") as? Int ?? 0
        frameRateControl.selectedSegmentIndex = [0: 0, 30: 1, 60: 2][defaults.object(forKey: "displayMaxFPS") as? Int ?? 60] ?? 2
        codecControl.selectedSegmentIndex = ["auto": 0, "h264": 1, "h265": 2][defaults.string(forKey: "videoCodec") ?? "h264"] ?? 1
        let savedWidth = defaults.object(forKey: "widthPhysicalMM") as? Int ?? CarPlayInfo.defaultWidthPhysicalMM
        iconSizeControl.selectedSegmentIndex = ReceiverConfiguration.iconSizes.firstIndex { $0.widthMM == savedWidth } ?? 1
        performanceControl.selectedSegmentIndex = BrowserPerformance.allCases.firstIndex(of:
            BrowserPerformance(rawValue: defaults.string(forKey: "browserPerformance") ?? "") ?? .auto) ?? 0
        autoRestartSwitch.isOn = defaults.object(forKey: "autoRestart") as? Bool ?? false
        showTouchesSwitch.isOn = defaults.bool(forKey: "showTouches")
        carButtonSwitch.isOn = defaults.object(forKey: "carButton") as? Bool ?? true
        let displayControls: [UIControl] = [resolutionControl, aspectRatioControl, sizeModeControl, frameRateControl, codecControl, iconSizeControl,
                                            performanceControl, autoRestartSwitch, showTouchesSwitch, carButtonSwitch]
        displayControls.forEach { $0.addTarget(self, action: #selector(displaySettingChanged), for: .valueChanged) }
        appearanceControl.selectedSegmentIndex = defaults.integer(forKey: "carPlayAppearance")
        appearanceControl.addTarget(self, action: #selector(appearanceChanged), for: .valueChanged)
        passwordField.isSecureTextEntry = true
        httpsMode.selectedSegmentIndex = HTTPSConfiguration.mode.rawValue
        httpsMode.addTarget(self, action: #selector(httpsModeChanged), for: .valueChanged)
        httpsDomainField.text = HTTPSConfiguration.domain
        httpsDomainField.keyboardType = .URL
        httpsTokenField.isSecureTextEntry = true
        httpsStatus.text = CWL("修改地址或证书后，重新启动 CarPlay 生效。")
        httpsTokenField.text = (try? HTTPSConfiguration.secret("duckToken")).flatMap { String(data: $0, encoding: .utf8) }
        httpsDomainField.addTarget(self, action: #selector(saveHTTPSFields), for: .editingDidEnd)
        httpsTokenField.addTarget(self, action: #selector(saveHTTPSFields), for: .editingDidEnd)
        passwordField.textContentType = .password
        ipField.keyboardType = .decimalPad
        let legacyPiPEnabled = defaults.object(forKey: "pictureInPictureEnabled") as? Bool ?? true
        pictureInPictureTiming.selectedSegmentIndex = defaults.object(forKey: "pictureInPictureTiming") as? Int ?? (legacyPiPEnabled ? 1 : 0)
        pictureInPictureTiming.addTarget(self, action: #selector(pictureInPictureTimingChanged), for: .valueChanged)
        keepAliveSwitch.isOn = defaults.object(forKey: "backgroundKeepAlive") as? Bool ?? true
        keepAliveSwitch.addTarget(self, action: #selector(keepAliveChanged), for: .valueChanged)
        locationKeepAlive.onLog = { [weak self] message in self?.log(message) }
        locationKeepAliveSwitch.isOn = defaults.object(forKey: "locationKeepAlive") as? Bool ?? false
        locationKeepAliveSwitch.addTarget(self, action: #selector(locationKeepAliveChanged), for: .valueChanged)
        autoStartSwitch.isOn = AutoStartPolicy.shared.masterEnabled
        autoStartSwitch.addTarget(self, action: #selector(autoStartChanged), for: .valueChanged)
        // 每 3 秒检查一次：连上仪表 Wi-Fi 且未在投屏时自动启动（可关）。
        // 条件需连续命中 2 次（约 6 秒）才启动；用户手动停止后不再自动启动，直到 Wi-Fi 断开。
        autoStartTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.updateCurrentWiFiName()
            self.updateInstrumentWiFiProbe()
            guard AutoStartPolicy.shared.canAutoStart, !self.running, !self.waitingForNetwork,
                  self.outputMode.zeehoProfile != nil else {
                self.autoStartTicks = 0
                return
            }
            // 30 分钟内用户还在用 App 才自动启动；太久没动就不擅自拉起 CarPlay。
            guard Date().timeIntervalSince(self.lastActiveAt) <= 30 * 60 else {
                self.autoStartTicks = 0
                return
            }
            self.autoStartTicks += 1
            guard self.autoStartTicks >= 2 else { return }
            self.autoStartTicks = 0
            self.log(CWL("自动启动：仪表 Wi-Fi 与蓝牙条件已满足，开始启动"))
            AutoStartCoordinator.shared.requestStart(reason: CWL("仪表 Wi-Fi 已连接"))
        }
        let savedOutput = defaults.object(forKey: "headUnitOutputV2") as? Int
        let previousOutput = defaults.object(forKey: "headUnitOutput") as? Int
        let legacyOutput: HeadUnitOutput = defaults.bool(forKey: "carLifeEnabled") ? .carLife : .browser
        let migratedOutput = previousOutput.map { $0 == 1 ? HeadUnitOutput.carLife : .browser } ?? legacyOutput
        let restoredOutput: HeadUnitOutput
        let homeDefaultKey = "didDefaultZeehoHome151"
        if !defaults.bool(forKey: homeDefaultKey) {
            restoredOutput = .zeehoAdaptive
            defaults.set(true, forKey: homeDefaultKey)
            defaults.set(HeadUnitOutput.zeehoAdaptive.rawValue, forKey: "headUnitOutputV2")
        } else if let saved = savedOutput.flatMap(HeadUnitOutput.init(rawValue:)) {
            if HeadUnitOutput.menuOrder.contains(saved) { restoredOutput = saved }
            else if saved.zeehoProfile != nil { restoredOutput = .zeehoAdaptive }
            else { restoredOutput = .zeehoAdaptive }
        } else {
            restoredOutput = migratedOutput
        }
        headUnitOutput.selectedSegmentIndex = restoredOutput.menuIndex
        headUnitOutput.addTarget(self, action: #selector(headUnitOutputChanged), for: .valueChanged)
        for (field, key) in [(zeehoAddressField, "zeehoAddress"), (zeehoSEPlusAddressField, "zeehoSEPlusAddress")] {
            field.text = defaults.string(forKey: key) ?? "192.168.0.1"
            field.keyboardType = .decimalPad
            field.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        }
        zeehoSEPlusAutomaticSwitch.isOn = defaults.object(forKey: "zeehoSEPlusAutomaticAddress") as? Bool ?? true
        zeehoSEPlusAutomaticSwitch.addTarget(self, action: #selector(zeehoAutomaticAddressChanged), for: .valueChanged)
        zeeho62AutomaticSwitch.isOn = defaults.object(forKey: "zeeho62AutomaticAddress") as? Bool ?? true
        zeeho62AutomaticSwitch.addTarget(self, action: #selector(zeehoAutomaticAddressChanged), for: .valueChanged)
        let savedZeehoFrameRate = ZeehoFrameRate(rawValue: defaults.integer(forKey: "zeehoSEPlusFrameRate")) ?? .fps25
        zeehoSEPlusFrameRateControl.selectedSegmentIndex = ZeehoFrameRate.allCases.firstIndex(of: savedZeehoFrameRate) ?? 0
        zeehoSEPlusFrameRateControl.addTarget(self, action: #selector(zeehoFrameRateChanged), for: .valueChanged)
        zeehoSEPlusCanvasControl.selectedSegmentIndex = (ZeehoCanvas(rawValue: defaults.integer(forKey: "zeehoSEPlusCanvas")) ?? .wide).rawValue
        zeehoSEPlusCanvasControl.addTarget(self, action: #selector(zeehoVideoSettingsChanged), for: .valueChanged)
        let savedSEPlusBitrate = ZeehoBitrate(rawValue: defaults.integer(forKey: "zeehoSEPlusBitrate")) ?? .auto
        zeehoSEPlusBitrateControl.selectedSegmentIndex = ZeehoBitrate.allCases.firstIndex(of: savedSEPlusBitrate) ?? 0
        zeehoSEPlusBitrateControl.addTarget(self, action: #selector(zeehoVideoSettingsChanged), for: .valueChanged)
        let savedSEPlusProfile = ZeehoEncodeProfile(rawValue: defaults.integer(forKey: "zeehoSEPlusEncodeProfile")) ?? .baseline
        zeehoSEPlusEncodeProfileControl.selectedSegmentIndex = ZeehoEncodeProfile.allCases.firstIndex(of: savedSEPlusProfile) ?? 0
        zeehoSEPlusEncodeProfileControl.addTarget(self, action: #selector(zeehoVideoSettingsChanged), for: .valueChanged)
        let savedCfmotoBitrate = ZeehoBitrate(rawValue: defaults.integer(forKey: "cfmotoBitrate")) ?? .auto
        cfmotoBitrateControl.selectedSegmentIndex = ZeehoBitrate.allCases.firstIndex(of: savedCfmotoBitrate) ?? 0
        cfmotoBitrateControl.addTarget(self, action: #selector(cfmotoEncodingChanged), for: .valueChanged)
        let savedCfmotoProfile = ZeehoEncodeProfile(rawValue: defaults.integer(forKey: "cfmotoEncodeProfile")) ?? .baseline
        cfmotoEncodeProfileControl.selectedSegmentIndex = ZeehoEncodeProfile.allCases.firstIndex(of: savedCfmotoProfile) ?? 0
        cfmotoEncodeProfileControl.addTarget(self, action: #selector(cfmotoEncodingChanged), for: .valueChanged)
        zeehoSEPlusVideoModeControl.selectedSegmentIndex = (ZeehoVideoMode(rawValue: defaults.integer(forKey: "zeehoSEPlusVideoMode")) ?? .transcode).rawValue
        let savedAE4iFrameRate = ZeehoFrameRate(rawValue: defaults.integer(forKey: "zeehoAE4iFrameRate")) ?? .fps25
        zeehoAE4iFrameRateControl.selectedSegmentIndex = ZeehoFrameRate.allCases.firstIndex(of: savedAE4iFrameRate) ?? 0
        zeehoAE4iFrameRateControl.addTarget(self, action: #selector(zeehoAE4iSettingsChanged), for: .valueChanged)
        let savedAE4iBitrate = ZeehoBitrate(rawValue: defaults.integer(forKey: "zeehoAE4iBitrate")) ?? .auto
        zeehoAE4iBitrateControl.selectedSegmentIndex = ZeehoBitrate.allCases.firstIndex(of: savedAE4iBitrate) ?? 0
        zeehoAE4iBitrateControl.addTarget(self, action: #selector(zeehoAE4iSettingsChanged), for: .valueChanged)
        let savedAE4iProfile = ZeehoEncodeProfile(rawValue: defaults.integer(forKey: "zeehoAE4iEncodeProfile")) ?? .baseline
        zeehoAE4iEncodeProfileControl.selectedSegmentIndex = ZeehoEncodeProfile.allCases.firstIndex(of: savedAE4iProfile) ?? 0
        zeehoAE4iEncodeProfileControl.addTarget(self, action: #selector(zeehoAE4iSettingsChanged), for: .valueChanged)
        zeehoSEPlusVideoModeControl.addTarget(self, action: #selector(zeehoVideoSettingsChanged), for: .valueChanged)
        for field in [eryaVideoPortField, eryaControlPortField] {
            field.keyboardType = .numberPad
            field.addTarget(self, action: #selector(saveMotorcycleAddress), for: .editingDidEnd)
        }
        motorcycleAddressField.keyboardType = .decimalPad
        motorcycleAddressField.addTarget(self, action: #selector(saveMotorcycleAddress), for: .editingDidEnd)
        loadMotorcycleAddress()
        cfmotoAddressField.text = defaults.string(forKey: "cfmotoAddress") ?? "192.168.0.1"
        cfmotoAddressField.keyboardType = .decimalPad
        cfmotoAddressField.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        ninebotAddressField.text = defaults.string(forKey: "ninebotAddress") ?? "192.168.1.1"
        ninebotAddressField.keyboardType = .decimalPad
        ninebotAddressField.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        ninebot43AddressField.text = defaults.string(forKey: "ninebot43Address") ?? "192.168.169.1"
        ninebot43AddressField.keyboardType = .decimalPad
        ninebot43AddressField.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        tailingAddressField.text = defaults.string(forKey: "tailingAddress") ?? "192.168.1.1"
        tailingAddressField.keyboardType = .decimalPad
        tailingAddressField.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        carLifeAddressField.text = defaults.string(forKey: "carLifeAddress")
        carLifeAddressField.keyboardType = .decimalPad
        carLifeAddressField.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        updateCarLifeStatus(CWL("等待启动 CarPlay。"))
        updateAirPlayStatus(CWL("等待启动 CarPlay。"))
        videoOutputSwitch.isOn = defaults.object(forKey: "videoOutputEnabled") as? Bool ?? true
        videoOutputSwitch.addTarget(self, action: #selector(videoOutputToggled), for: .valueChanged)
        browserMapSwitch.isOn = defaults.bool(forKey: "browserInstrumentMap")
        browserMapSwitch.addAction(UIAction { [weak self] _ in
            guard let self, !self.running else { return }
            UserDefaults.standard.set(self.browserMapSwitch.isOn, forKey: "browserInstrumentMap")
        }, for: .valueChanged)
        backgroundSurvivalControl.selectedSegmentIndex = backgroundSurvivalMode == .pictureInPicture ? 1 : 0
        backgroundSurvivalControl.addTarget(self, action: #selector(backgroundSurvivalChanged), for: .valueChanged)
        zeehoFormatControl.selectedSegmentIndex = ReceiverConfiguration.zeehoJPEGHandshake ? 1 : 0
        zeehoFormatControl.addTarget(self, action: #selector(zeehoFormatChanged), for: .valueChanged)
        videoOutputPortField.text = String(defaults.object(forKey: "videoOutputPort") as? Int ?? 9888)
        secureVideoOutputPortField.text = (defaults.object(forKey: "secureVideoOutputPort") as? Int).map { String($0) }
        for (field, label) in [(videoOutputPortField, CWL("HTTP 端口")), (secureVideoOutputPortField, CWL("HTTPS 端口"))] {
            field.keyboardType = .numberPad
            field.accessibilityLabel = label
            field.addTarget(self, action: #selector(videoOutputSettingChanged), for: .editingChanged)
            field.addTarget(self, action: #selector(saveBrowserPorts), for: .editingDidEnd)
            let toolbar = UIToolbar()
            toolbar.items = [.flexibleSpace(), UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak field] _ in
                field?.resignFirstResponder()
            })]
            toolbar.sizeToFit()
            field.inputAccessoryView = toolbar
        }
        nameField.addTarget(self, action: #selector(receiverNameChanged), for: .editingDidEnd)
        channelField.keyboardType = .numberPad
        [nameField, ipField, ssidField, passwordField, channelField, carLifeAddressField, tailingAddressField, ninebotAddressField, ninebot43AddressField, zeehoAddressField, zeehoSEPlusAddressField, cfmotoAddressField, motorcycleAddressField, eryaVideoPortField, eryaControlPortField, videoOutputPortField, secureVideoOutputPortField, httpsDomainField, httpsTokenField].forEach {
            $0.returnKeyType = .done
            $0.addTarget($0, action: #selector(UIResponder.resignFirstResponder), for: .editingDidEndOnExit)
            if $0.inputAccessoryView == nil {
                let field = $0
                let toolbar = UIToolbar()
                toolbar.items = [.flexibleSpace(), UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak field] _ in
                    field?.resignFirstResponder()
                })]
                toolbar.sizeToFit()
                field.inputAccessoryView = toolbar
            }
        }
    }

    @objc private func saveHeadUnitOutput() {
        UserDefaults.standard.set(outputMode.rawValue, forKey: "headUnitOutputV2")
        UserDefaults.standard.set(carLifeAddressField.text ?? "", forKey: "carLifeAddress")
        UserDefaults.standard.set(zeehoAddressField.text ?? "", forKey: "zeehoAddress")
        UserDefaults.standard.set(zeehoSEPlusAddressField.text ?? "", forKey: "zeehoSEPlusAddress")
        UserDefaults.standard.set(cfmotoAddressField.text ?? "", forKey: "cfmotoAddress")
        UserDefaults.standard.set(ninebotAddressField.text ?? "", forKey: "ninebotAddress")
        UserDefaults.standard.set(ninebot43AddressField.text ?? "", forKey: "ninebot43Address")
        UserDefaults.standard.set(tailingAddressField.text ?? "", forKey: "tailingAddress")
        refreshVideoOutputSummary()
    }
    @objc private func zeehoFrameRateChanged() {
        guard !running else { return }
        UserDefaults.standard.set(selectedZeehoFrameRate.rawValue, forKey: "zeehoSEPlusFrameRate")
        UserDefaults.standard.set(selectedZeehoSEPlusBitrate.rawValue, forKey: "zeehoSEPlusBitrate")
        UserDefaults.standard.set(selectedZeehoSEPlusEncodeProfile.rawValue, forKey: "zeehoSEPlusEncodeProfile")
        refreshVideoOutputSummary()
        reloadVisibleSettings()
    }
    @objc private func cfmotoEncodingChanged() {
        guard !running else { return }
        UserDefaults.standard.set(selectedCfmotoBitrate.rawValue, forKey: "cfmotoBitrate")
        UserDefaults.standard.set(selectedCfmotoEncodeProfile.rawValue, forKey: "cfmotoEncodeProfile")
        refreshVideoOutputSummary()
        reloadVisibleSettings()
    }

    @objc private func zeehoVideoSettingsChanged() {
        guard !running else { return }
        UserDefaults.standard.set(selectedZeehoCanvas.rawValue, forKey: "zeehoSEPlusCanvas")
        UserDefaults.standard.set(zeehoSEPlusVideoModeControl.selectedSegmentIndex, forKey: "zeehoSEPlusVideoMode")
        updateVideoAspect()
        refreshVideoOutputSummary()
        reloadVisibleSettings()
    }
    @objc private func zeehoAE4iSettingsChanged() {
        guard !running else { return }
        let defaults = UserDefaults.standard
        defaults.set(selectedZeehoAE4iFrameRate.rawValue, forKey: "zeehoAE4iFrameRate")
        defaults.set(selectedZeehoAE4iBitrate.rawValue, forKey: "zeehoAE4iBitrate")
        defaults.set(selectedZeehoAE4iEncodeProfile.rawValue, forKey: "zeehoAE4iEncodeProfile")
        refreshVideoOutputSummary()
        reloadVisibleSettings()
    }
    @objc private func zeehoAutomaticAddressChanged() {
        UserDefaults.standard.set(zeehoSEPlusAutomaticSwitch.isOn, forKey: "zeehoSEPlusAutomaticAddress")
        UserDefaults.standard.set(zeeho62AutomaticSwitch.isOn, forKey: "zeeho62AutomaticAddress")
        refreshVideoOutputSummary()
        reloadVisibleSettings()
    }
    private func loadMotorcycleAddress() {
        motorcycleLoadedAddressKey = motorcycleAddressKey
        eryaVideoPortField.text = UserDefaults.standard.string(forKey: motorcycleAddressKey + "-videoPort") ?? "11111"
        eryaControlPortField.text = UserDefaults.standard.string(forKey: motorcycleAddressKey + "-controlPort") ?? "11113"
        motorcycleAddressField.text = UserDefaults.standard.string(forKey: motorcycleAddressKey) ?? outputMode.motorcycleProfile?.defaultAddress ?? ""
        updateMotorcycleStatus(CWL("新增车型待实测。"))
    }
    @objc private func saveMotorcycleAddress() {
        guard let key = motorcycleLoadedAddressKey else { return }
        UserDefaults.standard.set(motorcycleAddressField.text ?? "", forKey: key)
        UserDefaults.standard.set(eryaVideoPortField.text ?? "", forKey: key + "-videoPort")
        UserDefaults.standard.set(eryaControlPortField.text ?? "", forKey: key + "-controlPort")
    }
    private func scanMotorcycleBluetooth() {
        guard !running, outputMode.motorcycleProfile?.transport == .thinkerRide else { return }
        motorcycleScanner?.stop(); motorcycleScanGeneration += 1
        let token = motorcycleScanGeneration, key = motorcycleBluetoothKey
        let scanner = ThinkerRideBLE(); motorcycleScanner = scanner
        var devices: [UUID: ThinkerRideBLE.Device] = [:]
        updateMotorcycleStatus(CWL("正在扫描仪表蓝牙，请等待 6 秒…"))
        scanner.scan(found: { device in devices[device.id] = device }, failure: { [weak self] message in
            guard let self, self.motorcycleScanGeneration == token else { return }
            self.updateMotorcycleStatus(message)
        })
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.motorcycleScanGeneration == token, !self.running else { scanner.stop(); return }
            scanner.stop(); self.motorcycleScanner = nil
            guard !devices.isEmpty else { self.updateMotorcycleStatus(CWL("未找到仪表蓝牙，请打开仪表互联页面后重试。")); return }
            let alert = UIAlertController(title: CWL("选择自己的仪表"), message: CWL("启动 CarPlay 时将连接并配对此仪表。"), preferredStyle: .alert)
            for item in devices.values.sorted(by: { $0.name == $1.name ? $0.id.uuidString < $1.id.uuidString : $0.name < $1.name }) {
                alert.addAction(UIAlertAction(title: item.name + " · " + item.id.uuidString.suffix(6), style: .default) { [weak self] _ in
                    guard let self, !self.running, self.motorcycleScanGeneration == token else { return }
                    UserDefaults.standard.set(item.id.uuidString, forKey: key)
                    UserDefaults.standard.set(item.name, forKey: key + "-name")
                    self.updateMotorcycleStatus(CWL("已选择仪表：{1}", [item.name])); self.reloadVisibleSettings()
                })
            }
            alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
            var presenter: UIViewController = self
            while let presented = presenter.presentedViewController { presenter = presented }
            presenter.present(alert, animated: true)
        }
    }
    @objc private func headUnitOutputChanged() {
        // 切换车型时清掉上一台仪表留下的识别信息与状态，避免「标题换了、内容还是上一台」。
        meterName = nil
        meterSizeText = nil
        meterIsTestFixture = false
        currentZeehoFPS = nil
        currentZeehoBitrateBps = nil
        zeehoStatsLabel.text = nil
        zeehoStatsLabel.isHidden = true
        zeehoAdaptiveSourceSize = nil
        zeehoAdaptiveAutoMatched = false
        if !zeehoTestRunning { clearZeehoTestLock() }
        updateConnectionCardTitle()
        saveMotorcycleAddress()
        motorcycleScanGeneration += 1; motorcycleScanner?.stop(); motorcycleScanner = nil
        loadMotorcycleAddress()
        saveHeadUnitOutput()
        refreshNetworkSummary()
        refreshVideoOutputSummary()
        updateVideoAspect()
        reloadVisibleSettings()
    }
    @objc private func audioSettingChanged() {
        UserDefaults.standard.set(selectedSoundOutput.rawValue, forKey: "soundOutput")
    }
    @objc private func autoStartChanged() {
        AutoStartPolicy.shared.masterEnabled = autoStartSwitch.isOn
        reloadVisibleSettings()
    }
    @objc private func zeehoFormatChanged() {
        ReceiverConfiguration.zeehoJPEGHandshake = zeehoFormatControl.selectedSegmentIndex == 1
        log(CWL("媒体格式改为 {1}，下次启动生效", [zeehoFormatControl.selectedSegmentIndex == 1 ? "JPEG" : "H.264"]))
    }
    @objc private func backgroundSurvivalChanged() {
        backgroundSurvivalMode = backgroundSurvivalControl.selectedSegmentIndex == 1 ? .pictureInPicture : .audio
        UserDefaults.standard.set(backgroundSurvivalMode.rawValue, forKey: "backgroundSurvivalMode")
        if backgroundSurvivalMode == .audio { videoSurface.previewFrameRate = nil }
        reloadVisibleSettings()
    }
    @objc private func receiverNameChanged() {
        guard !running else { return }
        UserDefaults.standard.set(nameField.text ?? "CarWithin", forKey: "receiverName")
    }

    /// Shows settings and, when needed, takes the user to the relevant connection settings.
    func revealSettings(wifi: Bool = false, output: Bool = false, vehicle: Bool = false) {
        view.endEditing(true)
        if let navigation = settingsNavigation {
            if wifi, activeWiFiForm == nil {
                navigation.popToRootViewController(animated: false)
                navigation.pushViewController(wifiPage(), animated: true)
            }
            return
        }
        let root = rootSettingsPage()
        let navigation = UINavigationController(rootViewController: root)
        navigation.navigationBar.prefersLargeTitles = false
        root.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.settingsNavigation?.view.endEditing(true)
            self?.settingsNavigation?.dismiss(animated: true) { self?.settingsDismissed() }
        })
        navigation.presentationController?.delegate = self
        if wifi { navigation.pushViewController(wifiPage(), animated: false) }
        if output { navigation.pushViewController(headUnitPage(), animated: false) }
        settingsNavigation = navigation
        present(navigation, animated: true)
    }

    fileprivate func settingsDismissed() {
        view.endEditing(true)
        UserDefaults.standard.set(nameField.text ?? "CarWithin", forKey: "receiverName")
        saveHeadUnitOutput()
        refreshNetworkSummary(); refreshVideoOutputSummary(); updateVideoAspect()
        updatePictureInPicturePolicy()
    }

    private var editingLockedFooter: String? { running ? CWL("CarPlay 运行中，停止后才能修改这些设置。") : nil }
    private func onOff(_ toggle: UISwitch) -> () -> String? { { toggle.isOn ? CWL("开") : CWL("关") } }
    private func page(_ title: String, _ build: @escaping () -> [SettingsSection]) -> SettingsPageController {
        SettingsPageController(title: title, build: build)
    }
    private func alert(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("好"), style: .default))
        (settingsNavigation ?? self).present(alert, animated: true)
    }

    private func aboutLinks() -> [SettingsRow] {
        [
            .externalLink(CWL("GitHub 项目"), icon: ("chevron.left.forwardslash.chevron.right", .systemIndigo)) {
                UIApplication.shared.open(Self.projectURL)
            },
            .action(CWL("检查更新"), icon: ("arrow.clockwise.circle.fill", .systemBlue), detail: nil) { [unowned self] in self.checkForUpdates() },
            .action(CWL("版本记录"), icon: ("clock.arrow.circlepath", .systemPurple)) { [unowned self] in
                self.showVersionHistory()
            },
            .page(CWL("赞赏与支持"), icon: ("hands.sparkles.fill", .systemOrange)) { ContributionsViewController() }
        ]
    }

    private func usagePage() -> SettingsPageController {
        page(CWL("使用说明")) { [unowned self] in
            [SettingsSection(CWL("使用说明"), [
                .guide(CWL("连接仪表 Wi-Fi"), icon: ("wifi", .systemBlue),
                       CWL("手机连接仪表 Wi-Fi（如 ZEEHO-xxxx），在「Wi-Fi 预设」里选中同名网络。")),
                .guide(CWL("绑定仪表蓝牙"), icon: ("antenna.radiowaves.left.and.right", .systemGreen),
                       CWL("在「蓝牙绑定」里扫描并绑定仪表蓝牙。")),
                .guide(CWL("启动投屏"), icon: ("play.circle.fill", .systemIndigo),
                       CWL("首页「仪表WiFi」「仪表蓝牙」都显示已连接后，点「启动本机 CarPlay」。")),
                .guide(CWL("画面与声音"), icon: ("speaker.wave.2.fill", .systemBlue),
                       CWL("画面在仪表显示；声音从 iPhone 或当前蓝牙音频输出播放，仪表视频通道没有声音。")),
                .guide(CWL("停止与排查"), icon: ("stop.circle.fill", .systemOrange),
                       CWL("要停止时点「停止投屏」；Wi-Fi/蓝牙未连接时不会启动，失败可在「关于」导出诊断。")),
                .guide(CWL("自动重连与自动唤醒"), icon: ("arrow.triangle.2.circlepath", .systemGreen),
                       CWL("两者都依赖仪表蓝牙：确认绑定的是这台仪表的蓝牙并保持开启；蓝牙断开时自动流程暂停，重连后自动继续；App 被上滑杀掉后无法自动拉起。")),
                .guide(CWL("车型不匹配或遇到问题"), icon: ("ladybug.fill", .systemRed),
                       CWL("车型显示未知、或切换后仍不匹配，或遇到不出画、黑屏、断连等问题：点下面「上传日志」，填写实际车型后提交，日志含界面事件和协议抓包。")),
                .action(CWL("一键提交BUG和建议"), icon: ("ladybug.fill", .systemRed)) { [unowned self] in
                    self.presentBugReport()
                },
                .action(CWL("失败自查"), icon: ("exclamationmark.magnifyingglass", .systemOrange)) { [unowned self] in
                    self.presentFailureSelfCheck()
                }
            ])]
        }
    }

    private func httpsHelpPage() -> SettingsPageController {
        page(CWL("HTTPS 低延迟")) {
            [
                SettingsSection(CWL("从 HTTP 接收页开始"), footer: CWL("在接收设备上打开 HTTP 接收页，点「配置 HTTPS」，再按页面步骤为该设备安装证书。"), []),
                SettingsSection(CWL("iPhone 和 iPad"), footer: CWL("下载描述文件后，在系统设置安装，再前往「通用 › 关于本机 › 证书信任设置」开启完全信任，最后打开 HTTPS 地址。"), []),
                SettingsSection("Android", footer: CWL("下载 Android 证书，按接收页指引在系统设置中安装为 CA 证书，再打开 HTTPS 地址。系统菜单名称随品牌而异。"), [])
            ]
        }
    }

    private var installedAppVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private var canAutomaticallyCheckUpdates: Bool {
        UIApplication.shared.applicationState == .active && !running
            && viewIfLoaded?.window != nil && presentedViewController == nil
    }

    private func checkForUpdates(manual: Bool = true) {
        guard UIApplication.shared.applicationState == .active else { return }
        if checkingForUpdates {
            updateCheckWatchdog?.cancel()
            updateCheckWatchdog = nil
            updateCheckTask?.cancel()
            updateCheckTask = nil
            checkingForUpdates = false
        }
        if !manual {
            guard canAutomaticallyCheckUpdates, AppUpdatePolicy().shouldCheck() else { return }
        }
        checkingForUpdates = true
        reloadVisibleSettings()
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.checkingForUpdates else { return }
            self.updateCheckTask?.cancel()
            self.updateCheckTask = nil
            self.checkingForUpdates = false
            self.reloadVisibleSettings()
            if manual { self.alert(CWL("检查更新超时"), CWL("网络没有响应，请稍后重试。")) }
        }
        updateCheckWatchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: watchdog)
        updateCheckTask = Task { [weak self] in
            guard let self else { return }
            defer {
                watchdog.cancel()
                self.updateCheckWatchdog = nil
                self.checkingForUpdates = false
                self.updateCheckTask = nil
                self.reloadVisibleSettings()
            }
            do {
                let release = try await CarWithinUpdateService.latest()
                try Task.checkCancellation()
                guard UIApplication.shared.applicationState == .active else { return }
                AppUpdatePolicy().succeeded()
                let installed = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0
                if release.build > installed {
                    self.presentUpdate(release)
                } else if manual {
                    self.alert(CWL("已是最新"), CWL("当前版本 ") + self.installedAppVersion + "（\(installed)）")
                }
            } catch {
                guard !Task.isCancelled else { return }
                AppUpdatePolicy().failed()
                if manual, self.settingsNavigation?.viewIfLoaded?.window != nil {
                    self.alert(CWL("检查更新失败"), error.localizedDescription)
                }
            }
        }
    }

    private func presentUpdate(_ release: CarWithinRelease) {
        let notes = release.notes.isEmpty ? CWL("包含问题修复和体验改进。") : release.notes
        let alert = UIAlertController(
            title: CWL("发现新版本 ") + release.version,
            message: notes,
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("稍后"), style: .cancel))
        alert.addAction(UIAlertAction(title: CWL("下载"), style: .default) { [weak self] _ in
            self?.downloadUpdate(release)
        })
        var host: UIViewController = settingsNavigation ?? self
        while let next = host.presentedViewController { host = next }
        host.present(alert, animated: true)
    }

    private func downloadUpdate(_ release: CarWithinRelease, attempt: Int = 0) {
        let progress = UIAlertController(title: CWL("正在下载 ") + release.version + "…", message: nil, preferredStyle: .alert)
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        spinner.translatesAutoresizingMaskIntoConstraints = false
        progress.view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: progress.view.centerXAnchor),
            spinner.bottomAnchor.constraint(equalTo: progress.view.bottomAnchor, constant: -22)
        ])
        var host: UIViewController = settingsNavigation ?? self
        while let next = host.presentedViewController { host = next }
        host.present(progress, animated: true)

        // 1.5.67：4 连接分段并行下载（服务器支持 Range），拼装后校验 SHA256。
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Updates", isDirectory: true)
        let destination = directory.appendingPathComponent("CarWithin-\(release.version).ipa")
        let partial = directory.appendingPathComponent("CarWithin-\(release.version).ipa.part")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: partial)

        var head = URLRequest(url: release.ipa, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        head.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let session = URLSession(configuration: .ephemeral)
        session.dataTask(with: head) { [weak self] data, response, error in
            guard let self else { return }
            let total = Self.contentRangeTotal(response)
            guard error == nil, !(data ?? Data()).isEmpty, total > 0 else {
                DispatchQueue.main.async {
                    progress.dismiss(animated: true) {
                        self.downloadRetry(release: release, attempt: attempt, message: CWL("无法获取文件大小"))
                    }
                }
                return
            }
            self.downloadSegments(release: release, attempt: attempt, total: total,
                                  into: partial, destination: destination, progress: progress)
        }.resume()
    }

    private static func contentRangeTotal(_ response: URLResponse?) -> Int64 {
        guard let http = response as? HTTPURLResponse,
              let range = http.value(forHTTPHeaderField: "Content-Range"),
              let totalText = range.split(separator: "/").last else { return 0 }
        return Int64(totalText) ?? 0
    }

    private func downloadSegments(release: CarWithinRelease, attempt: Int, total: Int64,
                                  into partial: URL, destination: URL, progress: UIAlertController) {
        let segments = 4
        let segSize = (total + Int64(segments - 1)) / Int64(segments)
        let group = DispatchGroup()
        let lock = NSLock()
        var failures: [String] = []
        let partsDir = partial.deletingLastPathComponent()
        var partURLs: [URL] = []
        let session = URLSession(configuration: .ephemeral)
        for index in 0..<segments {
            let start = Int64(index) * segSize
            let end = min(start + segSize - 1, total - 1)
            guard start <= end else { continue }
            var request = URLRequest(url: release.ipa, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
            request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
            let partURL = partsDir.appendingPathComponent("CarWithin-\(release.version).part.\(index)")
            partURLs.append(partURL)
            group.enter()
            session.dataTask(with: request) { data, response, error in
                defer { group.leave() }
                if let error {
                    lock.lock(); failures.append(error.localizedDescription); lock.unlock()
                    return
                }
                guard let data, let http = response as? HTTPURLResponse, http.statusCode == 206 else {
                    lock.lock(); failures.append(CWL("分段 {1} 响应异常", [String(index + 1)])); lock.unlock()
                    return
                }
                do { try data.write(to: partURL, options: .atomic) }
                catch {
                    lock.lock(); failures.append(error.localizedDescription); lock.unlock()
                }
            }.resume()
        }
        group.notify(queue: .global(qos: .userInitiated)) { [weak self] in
            guard let self else { return }
            var ok = failures.isEmpty
            if ok {
                do {
                    try? FileManager.default.removeItem(at: partial)
                    FileManager.default.createFile(atPath: partial.path, contents: nil)
                    let handle = try FileHandle(forWritingTo: partial)
                    defer { try? handle.close() }
                    for partURL in partURLs {
                        let data = try Data(contentsOf: partURL)
                        handle.write(data)
                    }
                } catch { ok = false }
            }
            for partURL in partURLs { try? FileManager.default.removeItem(at: partURL) }
            DispatchQueue.main.async {
                progress.dismiss(animated: true) {
                    if ok, FileManager.default.fileExists(atPath: partial.path) {
                        try? FileManager.default.removeItem(at: destination)
                        try? FileManager.default.moveItem(at: partial, to: destination)
                        if self.ipaDownloadIntact(destination, release: release) {
                            self.presentDownloadedUpdate(destination, release: release)
                        } else {
                            self.downloadRetry(release: release, attempt: attempt, message: CWL("文件校验不通过，请重试。"))
                        }
                        return
                    }
                    self.downloadRetry(release: release, attempt: attempt, message: failures.first ?? CWL("分段下载失败"))
                }
            }
        }
    }

    private func downloadRetry(release: CarWithinRelease, attempt: Int, message: String) {
        if attempt < 3 {
            downloadUpdate(release, attempt: attempt + 1)
        } else {
            alert(CWL("更新下载失败"), message)
        }
    }

    /// 下载完整性：有 SHA256 就校验 SHA，没有就校验大小下限（防下载到 HTML/半截文件）。
    private func ipaDownloadIntact(_ url: URL, release: CarWithinRelease) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        if data.count < 1_000_000 { return false }
        if let sha = release.sha256 {
            var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
            data.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &digest) }
            let hex = digest.map { String(format: "%02X", $0) }.joined()
            return hex == sha.uppercased()
        }
        return true
    }

    private func presentDownloadedUpdate(_ url: URL, release: CarWithinRelease) {
        let sheet = UIAlertController(title: CWL("已下载 ") + release.version,
                                      message: CWL("选择保存位置，或用全能签导入安装。"),
                                      preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: CWL("存储到文件"), style: .default) { [weak self] _ in
            guard let self else { return }
            let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
            (self.settingsNavigation ?? self).present(picker, animated: true)
        })
        sheet.addAction(UIAlertAction(title: CWL("分享 / 用全能签打开"), style: .default) { [weak self] _ in
            guard let self else { return }
            let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            (self.settingsNavigation ?? self).present(share, animated: true)
        })
        sheet.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        }
        (settingsNavigation ?? self).present(sheet, animated: true)
    }

    private func showVersionHistory() {
        let controller = VersionHistoryViewController()
        (settingsNavigation ?? self).present(UINavigationController(rootViewController: controller), animated: true)
    }

    // MARK: Root

    fileprivate func rootSettingsPage() -> SettingsPageController {
        page(CWL("设置")) { [unowned self] in
            var connection: [SettingsRow] = [
                .page(CWL("使用说明"), icon: ("book.fill", .systemOrange)) { [unowned self] in self.usagePage() }
            ]
            if needsNetworkDetails {
                connection.append(.page(CWL("Wi-Fi 与网络"), icon: ("wifi", .systemBlue), detail: {
                    WiFiPresetStore.selected()?.ssid ?? CWL("添加")
                }) { [unowned self] in self.presetsPage() })
            }
            connection.append(.page(CWL("蓝牙绑定"), icon: ("antenna.radiowaves.left.and.right", .systemGreen),
                detail: {
                    let snapshot = VehicleAutoStartManager.shared.snapshot
                    return snapshot.boundBLEName ?? snapshot.boundClassicName ?? CWL("未选择")
                }) {
                    VehicleAutoStartSettingsController(title: CWL("蓝牙绑定"))
                })
            connection.append(.page(CWL("输出设置"), icon: ("slider.horizontal.3", .systemGray)) { [unowned self] in self.headUnitPage() })
            connection.append(.page(CWL("唤醒设置"), icon: ("bolt.horizontal.circle.fill", .systemBlue), detail: { [unowned self] in self.zeehoBleWakeDetail() }) { [unowned self] in self.zeehoBleWakePage() })
            connection.append(.page(CWL("把件按键"), icon: ("dpad.fill", .systemPurple), detail: { CWL("上下/确认/返回/*") }) { ZeehoKeySettingsController() })
            if outputMode == .browser {
                connection.append(.page(CWL("HTTPS 设置"), icon: ("lock.shield", .systemBlue)) { [unowned self] in self.httpsSettingsPage() })
            }
            return [
                SettingsSection(CWL("连接与输出"), connection),
                SettingsSection("CarPlay", footer: CWL("停止投屏后可切换。纯地图只影响外接画面，请在手机上操作。等待副屏或副屏断开时显示主屏。"), [
                    .page(CWL("画面"), icon: ("rectangle.on.rectangle", .systemGreen), detail: { [unowned self] in
                        if self.outputMode.zeehoProfile != nil {
                            if let size = self.meterSizeText {
                                return size + " · " + String(self.selectedZeehoFrameRate.rawValue) + " FPS"
                            }
                            return CWL("跟随仪表上报尺寸")
                        }
                        if let motorcycle = self.outputMode.motorcycleProfile, motorcycle.transport != .thinkerRide { return CWL("跟随仪表上报尺寸") }
                        return self.outputMode.usesInstrumentWiFi ? CWL("仪表固定尺寸") : self.followsCarScreen ? CWL("跟随车机") : self.resolutionControl.selectedTitle.components(separatedBy: "（").first
                    }) { [unowned self] in self.displayPage() },
                    .control(CWL("副屏纯地图"), icon: ("map", .systemGreen), browserMapSwitch),
                    .control(CWL("CarPlay 外观"), icon: ("circle.lefthalf.filled", .systemBlue), appearanceControl),
                    .page(CWL("声音"), icon: ("speaker.wave.2.fill", .systemOrange), detail: { [unowned self] in
                        switch self.soundOutput {
                        case .carWithin: return CWL("接收设备播放")
                        case .phone: return CWL("iPhone 输出")
                        case .browser: return CWL("Wi-Fi 伴音")
                        }
                    }) { [unowned self] in self.soundPage() },
                    .control(CWL("驾驶位"), icon: ("steeringwheel", .systemTeal), driveControl),
                    .page(CWL("车辆"), icon: ("car.fill", .systemTeal)) { [unowned self] in self.vehiclePage() }
                ]),
                SettingsSection("电池", [
                    .page("电池与 BMS", icon: ("battery.100", .systemGreen)) { [unowned self] in self.antBMS.settingsPage() }
                ]),
                SettingsSection(CWL("支持"), [
                    .externalLink(CWL("关注作者"), icon: ("heart.fill", .systemRed), detail: CWL("抖音")) {
                        UIApplication.shared.open(Self.authorURL)
                    },
                    .page(CWL("实验区"), icon: ("flask.fill", .systemOrange)) { [unowned self] in self.experimentPage() },
                    .page(CWL("手动诊断"), icon: ("stethoscope", .systemTeal)) { [unowned self] in self.diagnosticsPage() },
                    .page(CWL("关于"), icon: ("info.circle.fill", .systemGray)) { [unowned self] in self.aboutPage() }
                ])
            ]
        }
    }

    // MARK: CarPlay 画面

    fileprivate func displayPage() -> SettingsPageController {
        page(CWL("画面")) { [unowned self] in
            if let profile = outputMode.motorcycleProfile {
                return [SettingsSection(profile.title, footer: profile.instructions, [.info(CWL("仪表画面"), profile.detail)]),
                    SettingsSection(CWL("图标"), [.control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl)])]
            }
            if let cfmoto = cfmotoProfile {
                let name = outputMode == .cfmoto5 ? CWL("春风 5 寸") : CWL("春风 6.2 寸")
                return [
                    SettingsSection(name, [.info(CWL("仪表画面"), "\(cfmoto.width)×\(cfmoto.height) · H.264 · PXC(TCP) · \(cfmoto.fps) FPS")]),
                    SettingsSection(CWL("图标"), [.control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl)])
                ]
            }
            if let profile = outputMode.zeehoProfile {
                let size = profile != .zeeho62 ? "跟随仪表上报尺寸" : profile.preferredSize.description
                return [
                    SettingsSection(headUnitOutput.selectedTitle, [.info(CWL("仪表画面"), "\(size) · H.264 · 目标 \(selectedZeehoFrameRate.rawValue) FPS")]),
                    SettingsSection(CWL("屏幕"), footer: CWL("开启后优先用仪表上报的宽高；超出合理范围或还没上报过，就回落到车型固定档。"), [
                        .control(CWL("跟随仪表上报尺寸"), icon: ("arrow.up.left.and.arrow.down.right", .systemTeal), followReportedSizeSwitch),
                        .info(CWL("上次上报"), meterSizeText ?? CWL("未获取"))
                    ]),
                    SettingsSection(CWL("图标"), [.control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl)])
                ]
            }
            if let mode = outputMode.ninebotMode {
                let format: String
                switch mode {
                case .fiveInch: format = CWL("848×480 · H.264 · 最高 30 FPS")
                case .sevenInch: format = CWL("1024×600 · H.264 · 最高 25 FPS")
                case .fourThreeInch: format = CWL("480×272 · JPEG · 最高 10 FPS")
                }
                return [
                    SettingsSection(headUnitOutput.selectedTitle, [
                        .info(CWL("仪表画面"), format)
                    ]),
                    SettingsSection(CWL("图标"), [.control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl)])
                ]
            }
            if outputMode == .tailing {
                return [
                    SettingsSection(CWL("台铃 4.3 寸"), footer: CWL("选择台铃输出时自动使用匹配的画面参数；切回其他输出后恢复原设置。"), [
                        .info(CWL("仪表画面"), CWL("480×272 · JPEG · 最高 20 FPS")),
                        .info(CWL("本机 CarPlay"), "960×544 · H.264 · 30 FPS")
                    ]),
                    SettingsSection(CWL("图标"), [.control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl)])
                ]
            }
            var size: [SettingsRow] = [.control(CWL("画面尺寸"), icon: ("aspectratio.fill", .systemGreen), sizeModeControl)]
            if followsCarScreen {
                size.append(.page(CWL("车机屏幕"), icon: ("display", .systemGreen), detail: { [unowned self] in
                    self.targetScreen?.title ?? CWL("尚未记录")
                }) { [unowned self] in self.screensPage() })
            }
            size.append(.control(followsCarScreen ? CWL("最高分辨率") : CWL("分辨率"), icon: ("arrow.up.left.and.arrow.down.right", .systemGreen), resolutionControl))
            if !followsCarScreen {
                size.append(.control(CWL("画面比例"), icon: ("aspectratio", .systemGreen), aspectRatioControl))
            }
            if UIDevice.current.userInterfaceIdiom == .pad, modeControl.selectedSegmentIndex != 2 {
                size.append(.control(CWL("CarPlay 方向"), icon: ("rotate.right.fill", .systemGreen), orientationControl))
            }
            let plan = planDisplay(for: targetScreen)
            return [
                SettingsSection(footer: (followsCarScreen
                    ? CWL("启动时先用勾选的屏幕或最近一次设置。第一个网页接管后，窗口尺寸变化会在 CarWithin 回到前台时应用。更大的窗口按最高分辨率等比缩小。")
                    : CWL("选择比例后按分辨率档位计算尺寸，短边至少 320 像素，实际值见下方。2K/4K 会增加发热和带宽。"))
                    + (!followsCarScreen && outputMode != .browser ? CWL("\n此输出受 1920×1080 限制，较长的竖屏比例以实际尺寸为准。") : "")
                    + CWL("\n下次启动：{1}×{2} · {3} FPS · {4}", [String(describing: plan.width), String(describing: plan.height), String(describing: plan.fps), String(describing: plan.codec.displayName)]), size),
                SettingsSection(footer: CWL("自动帧率根据主网页选择 30 或 60 FPS。支持 H.265 的主网页会优先使用 H.265。"), [
                    .control(CWL("视频编码"), icon: ("film.fill", .systemGreen), codecControl),
                    .control(CWL("帧率"), icon: ("gauge.with.dots.needle.67percent", .systemGreen), frameRateControl)
                ]),
                SettingsSection(footer: CWL("浏览器画面持续卡顿时，自动以更轻的画面重启 CarPlay（先降到 30 FPS，再降到 720P），每次连接最多两次。"), [
                    .control(CWL("自动重启"), icon: ("arrow.clockwise", .systemGreen), autoRestartSwitch)
                ]),
                SettingsSection(CWL("图标"), footer: CWL("图标越小，一页放下的越多。可以在「车机屏幕」为不同屏幕保存图标大小。"), [
                    .control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl)
                ]),
                SettingsSection(footer: editingLockedFooter, [])
            ].filter { !$0.rows.isEmpty || $0.footer != nil }
        }
    }

    /// Third level: screens CWL("跟随车机") has recorded. Tap to tick, swipe to delete.
    fileprivate func screensPage() -> SettingsPageController {
        page(CWL("车机屏幕")) { [unowned self] in
            let screens = CarScreenStore.screens()
            guard !screens.isEmpty else {
                return [SettingsSection(footer: CWL("启动 CarPlay 后，在车机浏览器打开接收页，屏幕会自动记录在这里。"), [])]
            }
            var rows: [SettingsRow] = screens.map { screen in
                var row = SettingsRow.action(screen.title) { CarScreenStore.setDefault(screen.key) }
                row.subtitle = { screen.subtitle }
                row.checked = { CarScreenStore.defaultKeyValue == screen.key }
                row.onDelete = { [unowned self] in
                    CarScreenStore.remove(screen.key)
                    if self.reportedScreen?.key == screen.key { self.reportedScreen = nil }
                }
                return row
            }
            var latest = SettingsRow.action(CWL("不勾选，使用最近一次")) { CarScreenStore.setDefault(nil) }
            latest.checked = { CarScreenStore.defaultKeyValue == nil }
            rows.append(latest)
            let iconRows = screens.map { screen in
                SettingsRow.page(screen.title, detail: {
                    ReceiverConfiguration.iconSizes.first { $0.widthMM == screen.iconWidthMM }?.title ?? CWL("跟随默认")
                }) { [unowned self] in
                    self.screenIconSizePage(key: screen.key, title: screen.title)
                }
            }
            return [
                SettingsSection(footer: CWL("启动时使用勾选的屏幕。左滑可删除。"), rows),
                SettingsSection(CWL("按屏幕设置图标大小"), iconRows)
            ]
        }
    }

    private func screenIconSizePage(key: String, title: String) -> SettingsPageController {
        page(title) {
            guard let screen = CarScreenStore.screens().first(where: { $0.key == key }) else { return [] }
            let choices: [(title: String, width: Int?)] =
                [(CWL("跟随默认"), nil)] + ReceiverConfiguration.iconSizes.map { ($0.title, Optional($0.widthMM)) }
            let rows = choices.map { choice in
                var row = SettingsRow.action(choice.title) { CarScreenStore.setIconWidth(choice.width, for: key) }
                row.checked = { screen.iconWidthMM == choice.width }
                return row
            }
            return [SettingsSection(footer: CWL("设置会在下次使用这块屏幕时应用。"), rows)]
        }
    }

    // MARK: 声音 / 车辆

    fileprivate func soundPage() -> SettingsPageController {
        page(CWL("声音")) { [unowned self] in
            let choices = SoundOutput.allCases.filter { output in
                switch output {
                case .carWithin: return receivesAudioFromAnotherDevice
                case .phone: return true
                case .browser: return true
                }
            }
            let rows = choices.map { output in
                let icons = ["speaker.wave.2.fill", "iphone", "wifi"]
                var row = SettingsRow.action(output.title, icon: (icons[output.rawValue], .systemOrange)) { [unowned self] in
                    guard !self.running else {
                        self.alert(CWL("请先停止 CarPlay"), CWL("停止后即可修改声音输出。"))
                        return
                    }
                    self.selectedSoundOutput = output
                    self.audioSettingChanged()
                }
                row.subtitle = { output.explanation }
                row.checked = { [unowned self] in self.soundOutput == output }
                return row
            }
            let footer: String
            if outputMode == .browser {
                footer = videoOutputSwitch.isOn
                    ? CWL("更改在下次启动 CarPlay 时生效。使用 Wi-Fi 伴音时，通话和 Siri 留在 iPhone。")
                    : CWL("打开局域网接收页后可使用 Wi-Fi 伴音。更改在下次启动 CarPlay 时生效。")
            } else {
                footer = CWL("仪表没有扬声器时建议选「随画面传输（Wi-Fi）」。默认值按 iOS 版本：iOS 17 及以上「由 iPhone 输出」，iOS 16 及以下「随画面传输（Wi-Fi）」——老系统在「由 iPhone 输出」时会在媒体协商阶段断开投屏。手动选择后会一直保留。更改在下次启动 CarPlay 时生效。")
            }
            return [
                SettingsSection(footer: footer, rows),
                SettingsSection(footer: CWL("当前声音路由与耳机选择。"), [
                    .info("当前声音路由", audioRouteDescription),
                    .control("选择耳机或扬声器", icon: ("headphones", .systemOrange), audioRoutePicker)
                ])
            ]
        }
    }

    fileprivate func vehiclePage() -> SettingsPageController {
        page(CWL("车辆")) { [unowned self] in
            var sections: [SettingsSection] = []
            if modeControl.selectedSegmentIndex != 2 {
                sections.append(SettingsSection(footer: CWL("车辆名称显示在 iPhone 的 CarPlay 车辆列表中。"), [
                    .field(CWL("车辆名称"), nameField, placeholder: "CarWithin")
                ]))
            }
            var button: [SettingsRow] = [.control(CWL("显示车辆按钮"), icon: ("car.side.fill", .systemTeal), carButtonSwitch)]
            if let data = customVehicleIcon ?? Self.carButtonIcon, let image = UIImage(data: data) {
                let thumbnail = UIImageView(image: image)
                thumbnail.layer.cornerRadius = 8
                thumbnail.clipsToBounds = true
                thumbnail.widthAnchor.constraint(equalToConstant: 36).isActive = true
                thumbnail.heightAnchor.constraint(equalToConstant: 36).isActive = true
                let preview = UILabel()
                preview.text = customVehicleIcon == nil ? CWL("当前图标 · 默认") : CWL("当前图标 · 自选图片")
                preview.font = .preferredFont(forTextStyle: .body)
                let row = UIStackView(arrangedSubviews: [thumbnail, preview])
                row.spacing = 12; row.alignment = .center
                button.append(.view(row))
            }
            if importingVehicleIcon {
                button.append(.info(CWL("正在读取照片…"), ""))
            } else if !running {
                button.append(.action(CWL("从照片选择图标"), icon: ("photo", .systemBlue)) { [unowned self] in
                    self.pickVehicleIcon()
                })
                if customVehicleIcon != nil {
                    button.append(.action(CWL("恢复默认图标")) { [unowned self] in
                        UserDefaults.standard.removeObject(forKey: Self.customVehicleIconKey)
                        self.reloadVisibleSettings()
                    })
                }
            }
            let footer = running ? CWL("停止 CarPlay 后可更换图标。") : CWL("图片会居中裁成正方形，下次启动 CarPlay 时生效。")
            sections.append(SettingsSection(CWL("CarPlay 车辆按钮"), footer: footer, button))
            return sections
        }
    }

    private func pickVehicleIcon() {
        guard !running, !importingVehicleIcon else { return }
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        (settingsNavigation ?? self).present(picker, animated: true)
    }

    private static func vehicleIconPNG(at url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 512,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        let size = CGSize(width: 120, height: 120)
        let image = UIImage(cgImage: thumbnail)
        let scale = max(size.width / image.size.width, size.height / image.size.height)
        let width = image.size.width * scale
        let height = image.size.height * scale
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).pngData { _ in
            image.draw(in: CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height))
        }
    }

    // MARK: Wi-Fi

    fileprivate func wifiPage() -> SettingsPageController { wifiForm(adding: false) }

    private func wifiForm(adding: Bool) -> SettingsPageController {
        let editable = !running && !waitingForNetwork
        let form = UUID()
        let previous = (ssidField.text, passwordField.text, channelField.text,
                        openNetworkSwitch.isOn, passwordLoadedForSSID, passwordStatus.text)
        let isAdding = adding && editable
        if isAdding {
            ssidField.text = ""; passwordField.text = ""; channelField.text = "36"
            openNetworkSwitch.isOn = false; passwordLoadedForSSID = nil; passwordStatus.text = nil
        }
        activeWiFiForm = form
        let title = isAdding ? CWL("添加 Wi-Fi") : editable ? CWL("编辑 Wi-Fi") : CWL("Wi-Fi 与网络")
        let controller = page(title) { [unowned self] in
            var current: [SettingsRow] = []
            if canDetectWiFiName && editable {
                current.append(.action(CWL("读取当前 Wi-Fi"), icon: ("antenna.radiowaves.left.and.right", .systemBlue)) { [unowned self] in
                    guard !self.running else { return }
                    self.detectNetwork()
                })
            }
            var fields: [SettingsRow] = []
            if modeControl.selectedSegmentIndex == 0 {
                fields.append(.field(CWL("本机 IP 地址"), ipField))
            }
            fields += [
                .field(CWL("Wi-Fi 名称"), ssidField),
                .field(CWL("密码"), passwordField, placeholder: CWL("开放网络留空")),
                .control(CWL("开放网络（无密码）"), openNetworkSwitch),
                .field(CWL("兼容信道"), channelField, placeholder: "36")
            ]
            var sections: [SettingsSection] = []
            if !current.isEmpty { sections.append(SettingsSection(current)) }
            sections.append(SettingsSection(footer: editingLockedFooter ?? CWL("返回自动保存。同名网络会更新原预设，兼容信道通常保持 36。"), fields))
            if editable, passwordStatus.text?.isEmpty == false { sections.append(SettingsSection([.note(passwordStatus)])) }
            return sections
        }
        controller.onLeave = { [weak self] in
            guard let self, self.activeWiFiForm == form else { return }
            self.activeWiFiForm = nil
            self.awaitingNetworkPermission = false
            guard editable, !self.running, !self.waitingForNetwork else { return }
            let hasName = !(self.ssidField.text ?? "").isEmpty
            if hasName, self.saveCurrentWiFiPreset() {
                self.refreshNetworkSummary()
                if WiFiCredentials.isTemporary(for: self.ssidField.text ?? "") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                        self?.alert(CWL("Wi-Fi 密码仅本次使用"), WiFiCredentials.temporaryNotice)
                    }
                }
                return
            }
            let reason = hasName ? self.passwordStatus.text : nil
            (self.ssidField.text, self.passwordField.text, self.channelField.text,
             self.openNetworkSwitch.isOn, self.passwordLoadedForSSID, self.passwordStatus.text) = previous
            self.refreshNetworkSummary()
            if let reason {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    self?.alert(CWL("Wi-Fi 未保存"), reason)
                }
            }
        }
        return controller
    }

    /// Select, edit or remove a saved Wi-Fi preset.
    fileprivate func zeehoTelemetryPage() -> SettingsPageController {
        page(CWL("极核遥测（实验）")) { [unowned self] in
            self.telemetryStatus.font = .preferredFont(forTextStyle: .footnote)
            self.telemetryStatus.textColor = .secondaryLabel
            self.telemetryStatus.numberOfLines = 0
            if self.telemetryStatus.text?.isEmpty != false {
                self.telemetryStatus.text = CWL("扫描车上的 FFE0 遥测模块（I6328A）。原厂车通常没有，扫不到是正常的。")
            }
            return [SettingsSection(footer: CWL("只读：扫描 FFE0 服务，连上后订阅 FFE2，解析 CF 帧并写日志；不会写任何数据、不影响投屏。"), [
                .action(CWL("扫描遥测模块"), icon: ("waveform.path.ecg", .systemTeal)) { [unowned self] in
                    self.startTelemetryProbe()
                },
                .action(CWL("PXC 查询探测（只读）"), icon: ("questionmark.circle", .systemBlue)) { [unowned self] in
                    self.receiver.probeZeehoControl()
                    self.log("[PXC-PROBE] 已发候选查询，回包见控制通道日志")
                },
                .action(CWL("BLE 全服务枚举（只读）"), icon: ("list.bullet.rectangle", .systemIndigo)) { [unowned self] in
                    self.startGattDump()
                },
                .action(CWL("停止"), icon: ("stop.circle", .systemRed)) { [unowned self] in
                    self.stopTelemetryProbe()
                    self.stopGattDump()
                },
                .note(self.telemetryStatus)
            ])]
        }
    }

    private func startTelemetryProbe() {
        stopTelemetryProbe()
        let probe = ZeehoTelemetryProbe()
        telemetryProbe = probe
        probe.onLog = { [weak self] message in self?.log(message) }
        probe.onState = { [weak self] state in self?.telemetryStatus.text = state }
        probe.start()
    }

    private func stopTelemetryProbe() {
        telemetryProbe?.stop()
        telemetryProbe = nil
    }

    private func startGattDump() {
        guard let id = VehicleAutoStartManager.shared.snapshot.boundBLEUUID else {
            alert(CWL("还没有绑定 BLE 蓝牙"), CWL("请先在「蓝牙绑定」里绑定仪表蓝牙。"))
            return
        }
        stopGattDump()
        VehicleAutoStartManager.shared.releaseForWake()
        let dump = ZeehoBleGattDump(identifier: id)
        gattDump = dump
        dump.onLog = { [weak self] message in self?.log("[GATT] " + message) }
        dump.onFinish = { [weak self] in
            self?.gattDump = nil
            VehicleAutoStartManager.shared.resumeAfterWake()
        }
        dump.start()
    }

    private func stopGattDump() {
        gattDump?.stop()
        gattDump = nil
    }

    private func presentWiFiQRScanner() {
        let scanner = WiFiQRScannerController()
        let nav = UINavigationController(rootViewController: scanner)
        scanner.onCode = { [weak self, weak scanner] code in
            guard let self else { return }
            scanner?.dismiss(animated: true)
            guard let credentials = WiFiJoin.parse(code) else {
                self.alert(CWL("二维码不认识"), CWL("没有从二维码里解析出 Wi-Fi 名称和密码。"))
                return
            }
            WiFiPresetStore.upsert(ssid: credentials.ssid, channel: 36, isOpen: credentials.password.isEmpty)
            WiFiPresetStore.select(credentials.ssid)
            if !credentials.password.isEmpty {
                try? WiFiCredentials.save(credentials.password, for: credentials.ssid)
            }
            self.ssidField.text = credentials.ssid
            self.passwordField.text = credentials.password
            self.log(CWL("扫码解析到仪表热点 {1}", [credentials.ssid]))
            self.joinWiFi(credentials: credentials)
        }
        (settingsNavigation ?? self).present(nav, animated: true)
    }

    private func joinSelectedWiFiPreset() {
        guard let preset = WiFiPresetStore.selected() else {
            alert(CWL("还没有选择热点"), CWL("先添加或扫码一个 Wi-Fi 预设。"))
            return
        }
        let password = (try? WiFiCredentials.password(for: preset.ssid)) ?? passwordField.text ?? ""
        joinWiFi(credentials: WiFiJoin.Credentials(ssid: preset.ssid, password: password))
    }

    private func joinWiFi(credentials: WiFiJoin.Credentials) {
        log(CWL("[WiFi] 正在加入 {1}…", [credentials.ssid]))
        Task { @MainActor [weak self] in
            let (ok, message) = await WiFiJoin.join(credentials)
            guard let self else { return }
            self.log("[WiFi] " + message)
            if ok {
                self.alert(CWL("已加入仪表热点"), message)
            } else {
                self.alert(CWL("一键加入失败"),
                           message + "\n" + CWL("SSID：{1}\n密码：{2}\n可在系统「设置 → Wi-Fi」里手动加入。",
                                                [credentials.ssid,
                                                 credentials.password.isEmpty ? CWL("（无密码）") : credentials.password]))
            }
        }
    }

    fileprivate func presetsPage() -> SettingsPageController {
        page(CWL("Wi-Fi 与网络")) { [unowned self] in
            let presets = WiFiPresetStore.presets()
            let editable = !running && !waitingForNetwork
            guard !presets.isEmpty else {
                return [SettingsSection(footer: editable ? CWL("添加预设后，切换网络时可直接选用。") : editingLockedFooter, editable ? [
                    .page(CWL("添加 Wi-Fi"), icon: ("plus", .systemBlue)) { [unowned self] in self.wifiForm(adding: true) }
                ] : [])]
            }
            let rows = presets.map { preset in
                var row = SettingsRow.action(preset.ssid) { [unowned self] in if editable { self.applyWiFiPreset(preset) } }
                if preset.isOpen { row.subtitle = { CWL("开放网络") } }
                row.checked = { WiFiPresetStore.selected()?.ssid == preset.ssid }
                row.onDelete = { [unowned self] in
                    guard !self.running else { return }
                    do { try WiFiCredentials.forget(preset.ssid) }
                    catch { self.alert(CWL("删除失败"), CWL("无法删除保存的密码，请重试。")); return }
                    WiFiPresetStore.remove(preset.ssid)
                    if self.ssidField.text == preset.ssid {
                        if let next = WiFiPresetStore.selected() { self.applyWiFiPreset(next) }
                        else {
                            self.ssidField.text = ""; self.passwordField.text = ""
                            self.passwordLoadedForSSID = nil; self.openNetworkSwitch.isOn = false
                            self.refreshNetworkSummary()
                        }
                    }
                }
                if !editable { row.onDelete = nil }
                return row
            }
            var sections = [SettingsSection(footer: editable ? CWL("轻点选用，左滑后确认删除。") : editingLockedFooter, rows)]
            if editable {
                sections.append(SettingsSection([.page(CWL("编辑当前预设"), icon: ("pencil", .systemBlue)) { [unowned self] in self.wifiPage() }]))
            }
            let quick = SettingsSection(footer: CWL("扫仪表投屏页的二维码，或直接加入已选热点。一键加入失败时会显示 SSID/密码，可到系统 Wi-Fi 手动连接。"), [
                .action(CWL("扫描仪表二维码"), icon: ("qrcode.viewfinder", .systemBlue)) { [unowned self] in
                    self.presentWiFiQRScanner()
                },
                .action(CWL("一键加入当前热点"), icon: ("wifi", .systemGreen)) { [unowned self] in
                    self.joinSelectedWiFiPreset()
                }
            ])
            sections.insert(quick, at: 0)
            return sections
        }
    }

    // MARK: 输出方式

    /// 测试投屏学到的尺寸（形如 "1024x488"）。之后所有投屏优先按它走。
    private static func savedTestedSize() -> InstrumentFrameSize? {
        guard let text = UserDefaults.standard.string(forKey: "lastTestedSize") else { return nil }
        let parts = text.split(separator: "x")
        guard parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]) else { return nil }
        return InstrumentFrameSize(width: width, height: height)
    }

    /// 上次测试投屏的结果（启动时不用再撞车型）。
    private func lastTestSummary() -> String {
        UserDefaults.standard.string(forKey: "lastTestInstrument") ?? CWL("先测尺寸与车型")
    }

    // MARK: 测试投屏 · 先识别锁定，再做稳定性轮测

    @objc private func diagnosisButtonTapped() {
        presentOneClickDiagnosis()
    }

    // MARK: 测试投屏 · 先识别锁定，再做稳定性轮测
    // 1.5.44：首页「测试投屏」入口删除，3 组 × 3 轮组合检测并入「一键诊断」，
    // 由 OneClickDiagnosisViewController 在 CarPlay 段结束后调用 beginZeehoComboTest()。
    private func beginZeehoComboTest() {
        guard !running, !waitingForNetwork, identity != nil, outputMode.zeehoProfile != nil,
              modeControl.selectedSegmentIndex == 1 else { return }
        testPatternMode = false
        zeehoTestRunning = true
        zeehoTestPhase = .identifying
        zeehoTestRound = 0
        zeehoTestGroupIndex = 0
        zeehoTestResults = ZeehoAdaptiveCombo.allCases.map { ZeehoComboTestResult(combo: $0) }
        clearZeehoTestLock()
        zeehoTestConsecutiveNoSession = 0
        meterName = nil
        meterSizeText = nil
        meterIsTestFixture = false
        log(CWL("测试投屏：先识别仪表并锁定尺寸/车型，识别成功后再做 3 轮稳定性测试"))
        refreshHomeHeaderAndButtons()
        startTestPatternPreview()
        scheduleZeehoTestGlobalTimeout()
        startZeehoIdentificationAttempt()
    }

    private func scheduleZeehoTestGlobalTimeout() {
        zeehoTestGlobalTimeout?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.zeehoTestRunning else { return }
            self.abortZeehoComboTest(CWL("测试超过 4 分钟，已停止。"))
        }
        zeehoTestGlobalTimeout = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 240, execute: item)
    }

    // MARK: 识别阶段

    private func startZeehoIdentificationAttempt() {
        guard zeehoTestRunning, zeehoTestPhase == .identifying,
              let index = zeehoTestGroupIndex,
              ZeehoAdaptiveCombo.allCases.indices.contains(index) else { return }
        let combo = ZeehoAdaptiveCombo.allCases[index]
        resetZeehoTestAttempt()
        zeehoTestAttemptStartedAt = Date()
        zeehoTestCurrentHUName = nil
        zeehoTestCurrentSize = nil
        meterName = nil
        meterSizeText = nil
        meterIsTestFixture = false
        zeehoAdaptiveAttemptIndex = index
        let text = CWL("识别仪表：第 {1}/{2} 组「{3}」", [
            String(index + 1), String(Self.zeehoComboCount), combo.title
        ])
        log(text + CWL("，最多等 8 秒"))
        updateZeehoStatus(text)
        testPatternMode = true
        toggleReceiver()
        if castPreflightInFlight {
            // 启动前 WiFi 预检是异步的；等预检完成后再继续本轮识别。
            scheduleZeehoIdentificationTimeout()
            return
        }
        guard running else {
            abortZeehoComboTest(CWL("测试投屏无法启动：{1}", [statusLabel.text ?? CWL("未知原因")]))
            return
        }
        if zeehoTestPhase == .identifying {
            updateZeehoStatus(text)
            scheduleZeehoIdentificationTimeout()
        }
    }

    private func scheduleZeehoIdentificationTimeout() {
        zeehoTestGroupTimeout?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.zeehoTestRunning, self.zeehoTestPhase == .identifying,
                  let index = self.zeehoTestGroupIndex,
                  self.zeehoTestLockedSize == nil else { return }
            let gotName = self.zeehoTestCurrentHUName ?? self.meterName
            self.log(gotName == nil
                ? CWL("识别：第 {1}/{2} 组 8 秒内没拿到 HUName/尺寸", [String(index + 1), String(Self.zeehoComboCount)])
                : CWL("识别：第 {1}/{2} 组已拿到 HUName，但没拿到画面尺寸/0x10", [String(index + 1), String(Self.zeehoComboCount)]))
            self.finishZeehoIdentificationAttempt(failure: nil)
        }
        zeehoTestGroupTimeout = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: item)
    }

    private func finishZeehoIdentificationAttempt(failure: String?) {
        guard zeehoTestRunning, zeehoTestPhase == .identifying, let index = zeehoTestGroupIndex else { return }
        zeehoTestGroupTimeout?.cancel(); zeehoTestGroupTimeout = nil
        let combo = ZeehoAdaptiveCombo.allCases[index]
        let detail = failure.map { CWL("（{1}）", [InstrumentErrorText.friendly($0)]) } ?? ""
        log(CWL("识别：{1} 未拿到数据{2}", [combo.title, detail]))
        zeehoTestGroupIndex = nil
        let next = index + 1
        guard next < Self.zeehoComboCount else {
            let finalMessage: String
            if (zeehoTestCurrentHUName ?? meterName) != nil {
                finalMessage = CWL("测试投屏未完成：已拿到 HUName，但 3 组都没有拿到画面尺寸/0x10。请确认仪表已打开投屏导航，并导出诊断。")
            } else {
                finalMessage = CWL("没连上仪表：3 组都没拿到 HUName/尺寸。请确认手机连着仪表 Wi-Fi、官方 App 已打开过「投屏导航」再划掉。")
            }
            abortZeehoComboTest(finalMessage)
            return
        }
        scheduleZeehoTestDelay(3) { [weak self] in
            guard let self, self.zeehoTestRunning, self.zeehoTestPhase == .identifying else { return }
            self.diagnosticHoldAutoStart(true)
            self.diagnosticSilentStop(true)
            defer {
                self.diagnosticSilentStop(false)
                self.diagnosticHoldAutoStart(false)
            }
            if self.running || self.waitingForNetwork { self.stop() }
            self.zeehoTestGroupIndex = next
            self.startZeehoIdentificationAttempt()
        }
    }

    private func maybeLockZeehoTestIdentification() {
        guard zeehoTestRunning, zeehoTestPhase == .identifying, zeehoTestLockedSize == nil else { return }
        if let size = zeehoTestCurrentSize {
            lockZeehoTestIdentification(size: size, huName: zeehoTestCurrentHUName)
        } else if let name = zeehoTestCurrentHUName,
                  let size = Self.inferredSize(forHUName: name) {
            lockZeehoTestIdentification(size: size, huName: name)
        }
    }

    private func lockZeehoTestIdentification(size: InstrumentFrameSize, huName: String?) {
        guard zeehoTestRunning, zeehoTestPhase == .identifying else { return }
        zeehoTestGroupTimeout?.cancel(); zeehoTestGroupTimeout = nil
        zeehoTestLockedSize = size
        zeehoTestLockedHUName = huName ?? meterName
        zeehoTestLockedModel = recognizedZeehoModel ?? CWL("未知型号")
        zeehoTestLockedNativeNewStack = Self.nativeNewStack(huName: zeehoTestLockedHUName, size: size)
        zeehoAdaptiveSourceSize = size
        rememberSizeForCurrentHUName(size)
        zeehoAdaptiveAutoMatched = true
        zeehoTestPhase = .rounds
        zeehoTestGroupIndex = nil
        zeehoTestRound = 0
        zeehoTestCurrentHUName = nil
        zeehoTestCurrentSize = nil
        let native = zeehoTestLockedNativeNewStack ? CWL("新协议") : CWL("旧协议")
        log(CWL("识别完成：{1} · {2} · {3} · 原生{4}；已锁定尺寸，开始 3 轮稳定性测试", [
            zeehoTestLockedHUName ?? CWL("HUName 未知"), size.description,
            zeehoTestLockedModel ?? CWL("未知型号"), native
        ]))
        updateZeehoStatus(CWL("已识别 {1} · {2}，开始稳定性测试", [
            size.description, zeehoTestLockedModel ?? CWL("未知型号")
        ]))
        log(CWL("[COMBO] 识别完成，保留测试画面 3 秒后开始第 1 组"))
        scheduleZeehoTestDelay(3) { [weak self] in
            guard let self, self.zeehoTestRunning, self.zeehoTestPhase == .rounds else { return }
            self.diagnosticHoldAutoStart(true)
            self.diagnosticSilentStop(true)
            defer {
                self.diagnosticSilentStop(false)
                self.diagnosticHoldAutoStart(false)
            }
            if self.running || self.waitingForNetwork { self.stop() }
            self.log(CWL("[COMBO] start 第 1/{1} 轮 · 第 1/{2} 组", [String(Self.zeehoTestRounds), String(Self.zeehoComboCount)]))
            self.zeehoTestGroupIndex = 0
            self.startZeehoRoundAttempt()
        }
    }

    // MARK: 稳定性轮测

    private func startZeehoRoundAttempt(reuseSession: Bool = false) {
        guard zeehoTestRunning, zeehoTestPhase == .rounds,
              zeehoTestRound < Self.zeehoTestRounds,
              let index = zeehoTestGroupIndex,
              ZeehoAdaptiveCombo.allCases.indices.contains(index) else {
            if zeehoTestRunning, zeehoTestPhase == .rounds { finishZeehoComboTest() }
            return
        }
        let combo = ZeehoAdaptiveCombo.allCases[index]
        resetZeehoTestAttempt()
        zeehoTestAttemptStartedAt = Date()
        zeehoAdaptiveAttemptIndex = index
        let text = CWL("稳定性测试：第 {1}/{2} 轮 · 第 {3}/{4} 组「{5}」", [
            String(zeehoTestRound + 1), String(Self.zeehoTestRounds),
            String(index + 1), String(Self.zeehoComboCount), combo.title
        ]) + (combo.usesLegacyStack ? CWL("（旧协议固定 25）") : CWL("（60 FPS / 15M 目标）"))
        log(text + CWL("，最多等 10 秒首帧"))
        updateZeehoStatus(text)
        testPatternMode = true
        if reuseSession, running {
            // 组内下一轮复用当前会话：不再 stop/start、不重新握手，直接开始测帧率。
            log(CWL("[COMBO] 复用当前会话测帧率"))
            zeehoTestFirstFrameArrived()
            return
        }
        toggleReceiver()
        guard running else {
            abortZeehoComboTest(CWL("测试投屏无法启动：{1}", [statusLabel.text ?? CWL("未知原因")]))
            return
        }
        if zeehoTestPhase == .rounds, zeehoTestGroupIndex == index {
            updateZeehoStatus(text)
            scheduleZeehoRoundTimeout()
        }
    }

    private func scheduleZeehoRoundTimeout() {
        zeehoTestGroupTimeout?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.zeehoTestRunning, self.zeehoTestPhase == .rounds,
                  let index = self.zeehoTestGroupIndex,
                  self.zeehoTestFirstFrameAt == nil else { return }
            let combo = ZeehoAdaptiveCombo.allCases[index]
            if self.zeehoTestConnected {
                self.log(CWL("稳定性：{1} 第 {2}/{3} 轮 10 秒内没有首帧", [
                    combo.title, String(self.zeehoTestRound + 1), String(Self.zeehoTestRounds)
                ]))
            } else {
                self.log(CWL("稳定性：{1} 第 {2}/{3} 轮 10 秒内没连上仪表{4}", [
                    combo.title, String(self.zeehoTestRound + 1), String(Self.zeehoTestRounds),
                    combo.usesLegacyStack ? CWL("（旧协议可能不支持该仪表）") : ""
                ]))
            }
            self.finishZeehoRoundAttempt(failure: nil)
        }
        zeehoTestGroupTimeout = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: item)
    }

    /// 输出栈在状态里报「正在投屏」时说明第一帧已发出。
    private func noteZeehoTestState(_ message: String) {
        if message.contains(CWL("仪表已连接")) || message.contains(CWL("正在投屏")) {
            zeehoTestConnected = true
        }
        if zeehoTestPhase == .rounds, message.contains(CWL("正在投屏")) {
            zeehoTestFirstFrameArrived()
        }
    }

    private func zeehoTestFirstFrameArrived() {
        guard zeehoTestRunning, zeehoTestPhase == .rounds,
              let index = zeehoTestGroupIndex, zeehoTestFirstFrameAt == nil else { return }
        zeehoTestFirstFrameAt = Date()
        zeehoTestGroupTimeout?.cancel(); zeehoTestGroupTimeout = nil
        zeehoTestFrameCount = 0
        zeehoTestMeasurementStartedAt = Date()
        log(CWL("稳定性：{1} 第 {2}/{3} 轮已出画面，测 3 秒帧率", [
            ZeehoAdaptiveCombo.allCases[index].title,
            String(zeehoTestRound + 1), String(Self.zeehoTestRounds)
        ]))
        statusLabel.text = CWL("稳定性测试：第 {1}/{2} 轮 · 第 {3}/{4} 组已出画面，正在测帧率…", [
            String(zeehoTestRound + 1), String(Self.zeehoTestRounds),
            String(index + 1), String(Self.zeehoComboCount)
        ])
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.zeehoTestRunning, self.zeehoTestPhase == .rounds,
                  self.zeehoTestGroupIndex == index,
                  let started = self.zeehoTestMeasurementStartedAt else { return }
            let elapsed = Date().timeIntervalSince(started)
            self.zeehoTestMeasuredFPS = elapsed > 0 ? Double(self.zeehoTestFrameCount) / elapsed : nil
            self.finishZeehoRoundAttempt(failure: nil)
        }
        zeehoTestMeasureTimeout = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: item)
    }

    private func zeehoTestFrameSent() {
        guard zeehoTestPhase == .rounds, zeehoTestGroupIndex != nil,
              zeehoTestMeasurementStartedAt != nil else { return }
        zeehoTestFrameCount += 1
    }

    private func finishZeehoRoundAttempt(failure: String?) {
        guard zeehoTestRunning, zeehoTestPhase == .rounds, let index = zeehoTestGroupIndex else { return }
        zeehoTestGroupTimeout?.cancel(); zeehoTestGroupTimeout = nil
        zeehoTestMeasureTimeout?.cancel(); zeehoTestMeasureTimeout = nil
        let combo = ZeehoAdaptiveCombo.allCases[index]
        var attempt = ZeehoTestAttempt()
        attempt.connected = zeehoTestConnected
        attempt.sizeText = zeehoTestReportedSizeText
        attempt.firstFrameSeconds = zeehoTestFirstFrameAt.map {
            $0.timeIntervalSince(zeehoTestAttemptStartedAt ?? $0)
        }
        attempt.fps = zeehoTestMeasuredFPS
        attempt.failure = failure
        attempt.mismatch = zeehoTestMismatch
        if let locked = zeehoTestLockedSize,
           let reportedText = zeehoTestReportedSizeText,
           let reported = Self.parseFrameSize(reportedText),
           reported != locked {
            attempt.mismatch = true
            attempt.failure = attempt.failure ?? CWL("仪表上报 {1}，与锁定的 {2} 不符",
                                                     [reported.description, locked.description])
        }
        if zeehoTestResults.indices.contains(index) {
            zeehoTestResults[index].attempts.append(attempt)
        }
        if attempt.connected { zeehoTestConsecutiveNoSession = 0 }
        else { zeehoTestConsecutiveNoSession += 1 }
        let rate = zeehoTestResults.indices.contains(index) ? zeehoTestResults[index].successCount : 0
        let total = zeehoTestResults.indices.contains(index) ? zeehoTestResults[index].attempts.count : 0
        log(CWL("稳定性：{1} 第 {2}/{3} 轮 → {4}（{5}/{6}）", [
            combo.title, String(zeehoTestRound + 1), String(Self.zeehoTestRounds),
            attempt.shortLine, String(rate), String(total)
        ]))
        zeehoTestGroupIndex = nil
        if zeehoTestConsecutiveNoSession >= 3 {
            abortZeehoComboTest(CWL("连续 3 次都没连上仪表（没有 0x10/回连），已停止。请检查 Wi-Fi、官方 App 的「投屏导航」是否打开过。"))
            return
        }
        // 组-major：同组三轮先跑完，再换下一组。
        // 组内下一轮复用当前会话（不 stop/start、不重新握手），换组才重启（全程静默 + 诊断页覆盖）。
        let nextRound = zeehoTestRound + 1
        if nextRound < Self.zeehoTestRounds {
            log(CWL("[COMBO] 保留会话 3 秒，准备同组第 {1}/{2} 轮", [String(nextRound + 1), String(Self.zeehoTestRounds)]))
            scheduleZeehoTestDelay(3) { [weak self] in
                guard let self, self.zeehoTestRunning, self.zeehoTestPhase == .rounds else { return }
                self.zeehoTestRound = nextRound
                self.zeehoTestGroupIndex = index
                self.log(CWL("[COMBO] start 第 {1}/{2} 轮 · 第 {3}/{4} 组（复用会话）", [
                    String(nextRound + 1), String(Self.zeehoTestRounds),
                    String(index + 1), String(Self.zeehoComboCount)
                ]))
                self.startZeehoRoundAttempt(reuseSession: true)
            }
            return
        }
        let nextCombo = index + 1
        if nextCombo < Self.zeehoComboCount {
            log(CWL("[COMBO] 保留上一帧 3 秒，准备下一组"))
            scheduleZeehoTestDelay(3) { [weak self] in
                guard let self, self.zeehoTestRunning, self.zeehoTestPhase == .rounds else { return }
                self.diagnosticHoldAutoStart(true)
                self.diagnosticSilentStop(true)
                defer {
                    self.diagnosticSilentStop(false)
                    self.diagnosticHoldAutoStart(false)
                }
                if self.running || self.waitingForNetwork { self.stop() }
                self.log(CWL("[COMBO] start 第 1/{1} 轮 · 第 {2}/{3} 组", [
                    String(Self.zeehoTestRounds), String(nextCombo + 1), String(Self.zeehoComboCount)
                ]))
                self.zeehoTestRound = 0
                self.zeehoTestGroupIndex = nextCombo
                self.startZeehoRoundAttempt()
            }
        } else {
            finishZeehoComboTest()
        }
    }

    // MARK: 收尾 / 取消

    private func resetZeehoTestAttempt() {
        zeehoTestGroupTimeout?.cancel(); zeehoTestGroupTimeout = nil
        zeehoTestMeasureTimeout?.cancel(); zeehoTestMeasureTimeout = nil
        zeehoTestConnected = false
        zeehoTestFirstFrameAt = nil
        zeehoTestFrameCount = 0
        zeehoTestMeasurementStartedAt = nil
        zeehoTestMeasuredFPS = nil
        zeehoTestReportedSizeText = nil
        zeehoTestMismatch = false
        clearZeehoDiagnostic()
    }

    /// 清掉上一轮失败留下的「诊断：…」，避免新会话里同时显示“正在投屏”和旧错误。
    private func clearZeehoDiagnostic() {
        if zeehoStatsLabel.text?.hasPrefix(CWL("诊断：")) == true {
            zeehoStatsLabel.text = nil
            zeehoStatsLabel.isHidden = true
        }
    }

    /// 测试结束后解除识别锁定；下次换车型/自动匹配不会再被旧尺寸卡住。
    private func clearZeehoTestLock() {
        zeehoTestLockedSize = nil
        zeehoTestLockedHUName = nil
        zeehoTestLockedModel = nil
        zeehoTestLockedNativeNewStack = false
    }

    private func scheduleZeehoTestDelay(_ seconds: Double, _ work: @escaping () -> Void) {
        zeehoTestSettleWorkItem?.cancel()
        let token = UUID()
        zeehoTestStepToken = token
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.zeehoTestRunning, self.zeehoTestStepToken == token else { return }
            work()
        }
        zeehoTestSettleWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func cancelZeehoTestTimers() {
        zeehoTestGroupTimeout?.cancel(); zeehoTestGroupTimeout = nil
        zeehoTestMeasureTimeout?.cancel(); zeehoTestMeasureTimeout = nil
        zeehoTestSettleWorkItem?.cancel(); zeehoTestSettleWorkItem = nil
        zeehoTestGlobalTimeout?.cancel(); zeehoTestGlobalTimeout = nil
        zeehoTestStepToken = UUID()
    }

    private func cancelZeehoComboTest() {
        guard zeehoTestRunning || testingCasting else { return }
        cancelWiFiPreflight()
        zeehoTestRunning = false
        zeehoTestPhase = .idle
        zeehoTestGroupIndex = nil
        testPatternMode = false
        testingCasting = false
        stopTestPatternPreview()
        cancelZeehoTestTimers()
        clearZeehoTestLock()
        diagnosticComboRunning = false
        log(CWL("组合检测已取消"))
        if running || waitingForNetwork { stop() }
        statusLabel.text = CWL("已取消，可在「一键诊断」里重试")
        updateZeehoStatus(statusLabel.text ?? "")
        refreshHomeHeaderAndButtons()
    }

    private func abortZeehoComboTest(_ message: String) {
        guard zeehoTestRunning else { return }
        zeehoTestRunning = false
        zeehoTestPhase = .idle
        zeehoTestGroupIndex = nil
        testPatternMode = false
        testingCasting = false
        stopTestPatternPreview()
        cancelZeehoTestTimers()
        clearZeehoTestLock()
        if running || waitingForNetwork { stop() }
        log(CWL("组合检测已停止：{1}", [message]))
        _ = ProtocolTrace.shared.saveOnFailure(CWL("组合检测：") + message)
        statusLabel.text = message
        updateZeehoStatus(message)
        if diagnosticComboRunning {
            diagnosticComboRunning = false
            onDiagnosticComboFailed?(message)
            return
        }
        let alert = UIAlertController(title: CWL("组合检测未完成"), message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("好"), style: .default))
        (settingsNavigation ?? self).present(alert, animated: true)
    }

    private func finishZeehoComboTest() {
        guard zeehoTestRunning else { return }
        zeehoTestRunning = false
        zeehoTestPhase = .idle
        zeehoTestGroupIndex = nil
        testPatternMode = false
        testingCasting = false
        stopTestPatternPreview()
        cancelZeehoTestTimers()
        // 诊断组合结束后保留会话（页面 9 宫格继续显示到上传/汇总），不在此停投屏。
        if (running || waitingForNetwork), !diagnosticComboRunning { stop() }
        let recommendation = zeehoTestRecommendation()
        if let recommendation {
            saveZeehoTestResult(recommendation)
            reloadVisibleSettings()
        }
        if diagnosticComboRunning {
            diagnosticComboRunning = false
            clearZeehoTestLock()
            let results = zeehoTestResults
            onDiagnosticComboFinished?(results, recommendation)
            return
        }
        let numbers = ["①", "②", "③"]
        let lines = zeehoTestResults.enumerated().map { offset, result in
            let mark = result.attempts.isEmpty ? "❌"
                : (result.successCount == result.attempts.count ? "✅"
                    : (result.successCount > 0 || result.attempts.contains(where: { $0.connected }) ? "⚠️" : "❌"))
            return "\(numbers.indices.contains(offset) ? numbers[offset] : "\(offset + 1)") \(result.combo.title)  \(mark) \(result.summaryLine)"
        }.joined(separator: "\n")
        var header = CWL("测试完成（{1} 轮 × {2} 组；新协议按 60 FPS / 15 Mbit 目标）", [String(Self.zeehoTestRounds), String(Self.zeehoComboCount)])
        if let size = zeehoTestLockedSize {
            header += "\n" + CWL("已识别：{1} · {2} · {3}", [
                zeehoTestLockedHUName ?? CWL("HUName 未知"), size.description,
                zeehoTestLockedModel ?? CWL("未知型号")
            ])
        }
        var message = header + "\n\n" + lines
        if let recommendation {
            if recommendation.downgrade {
                message += "\n\n" + CWL("推荐（降级）：{1} · {2} · {3}/{4} 稳定 · 旧协议固定 25 FPS/2.5 Mbit；新协议 {5}/{6}，不如旧协议稳，原生新协议仍需修。", [
                    recommendation.combo.title, recommendation.size.description,
                    String(recommendation.successCount), String(recommendation.attemptCount),
                    String(zeehoTestNewStackSuccessCount()), String(zeehoTestNewStackAttemptCount())
                ])
            } else if let frameRate = recommendation.frameRate {
                let bitrate = recommendation.bitrate?.rawValue == ZeehoBitrate.auto.rawValue ? CWL("自动码率")
                    : "\(recommendation.bitrate?.rawValue ?? 0) Mbit/s"
                let measured = recommendation.minimumFPS.map { String(format: "%.1f", $0) } ?? CWL("未知")
                message += "\n\n" + CWL("推荐：{1} · {2} · 60 目标最差 {3} FPS → 推荐 {4} FPS · {5} · {6}", [
                    recommendation.combo.title, recommendation.size.description, measured,
                    String(frameRate.rawValue), bitrate,
                    recommendation.encodeProfile?.title ?? CWL("Baseline（兼容）")
                ])
            } else {
                message += "\n\n" + CWL("推荐：{1} · {2} · {3}/{4} 稳定（旧协议固定 25 FPS）", [
                    recommendation.combo.title, recommendation.size.description,
                    String(recommendation.successCount), String(recommendation.attemptCount)
                ])
            }
        } else {
            _ = ProtocolTrace.shared.saveOnFailure(CWL("测试投屏：稳定性测试没有可用组合"))
            message += "\n\n" + CWL("该仪表不在已知组合内。已保留最后一份抓包，可在「关于」里查看。")
        }
        // 汇总内容已经用锁定值生成；这里解除锁定，避免之后换车型还被旧尺寸卡住。
        clearZeehoTestLock()
        log(message)
        statusLabel.text = recommendation.map { CWL("测试完成：推荐 {1}", [$0.combo.title]) }
            ?? CWL("测试完成：没有可用组合")
        updateZeehoStatus(statusLabel.text ?? "")
        let summary = UIAlertController(title: CWL("测试投屏结果"), message: message, preferredStyle: .alert)
        if let recommendation {
            let actionTitle = recommendation.downgrade ? CWL("应用降级设置") : CWL("应用推荐设置")
            summary.addAction(UIAlertAction(title: actionTitle, style: .default) { [weak self] _ in
                self?.applyZeehoTestRecommendation(recommendation)
            })
        }
        summary.addAction(UIAlertAction(title: CWL("关闭"), style: .cancel))
        (settingsNavigation ?? self).present(summary, animated: true)
    }

    private func zeehoTestNewStackSuccessCount() -> Int {
        zeehoTestResults.filter { !$0.combo.usesLegacyStack }.reduce(0) { $0 + $1.successCount }
    }

    private func zeehoTestNewStackAttemptCount() -> Int {
        zeehoTestResults.filter { !$0.combo.usesLegacyStack }.reduce(0) { $0 + $1.attempts.count }
    }

    // MARK: 推荐 / 应用

    private func zeehoTestRecommendation() -> ZeehoTestRecommendation? {
        let candidates = zeehoTestResults.filter { $0.successCount > 0 }
        guard var best = candidates.max(by: { lhs, rhs in
            if lhs.successCount != rhs.successCount { return lhs.successCount < rhs.successCount }
            let leftFPS = lhs.minimumFPS ?? 0, rightFPS = rhs.minimumFPS ?? 0
            if abs(leftFPS - rightFPS) > 0.5 { return leftFPS < rightFPS }
            let leftNative = !lhs.combo.usesLegacyStack == zeehoTestLockedNativeNewStack
            let rightNative = !rhs.combo.usesLegacyStack == zeehoTestLockedNativeNewStack
            if leftNative != rightNative { return !leftNative && rightNative }
            return lhs.combo.rawValue > rhs.combo.rawValue
        }), let size = zeehoTestLockedSize else { return nil }
        // 1.5.69：老屏（≤1024×600）优先新协议 H.264，只要最差 FPS ≥25 就用它；JPEG 仅兜底。
        if size.width <= 1024, size.height <= 600,
           let h264 = candidates.first(where: { $0.combo == .newH264 }),
           (h264.minimumFPS ?? 0) >= 25 {
            best = h264
        }
        let isNative = !best.combo.usesLegacyStack == zeehoTestLockedNativeNewStack
        let downgrade = zeehoTestLockedNativeNewStack && best.combo.usesLegacyStack
        let measuredFPS = best.minimumFPS ?? 0
        // 只有 1/3 成功的组合不配拿高帧率，保守 25；2/3 以上才按最差 FPS 反推。
        let frameRate: ZeehoFrameRate? = best.combo.usesLegacyStack ? nil
            : (best.successCount >= 2 ? Self.recommendedFrameRate(for: measuredFPS) : .fps25)
        let bitrate: ZeehoBitrate? = best.combo.usesLegacyStack ? nil
            : Self.recommendedTestBitrate(size: size, frameRate: frameRate ?? .fps25)
        return ZeehoTestRecommendation(
            combo: best.combo, size: size,
            model: zeehoTestLockedModel, huName: zeehoTestLockedHUName,
            successCount: best.successCount, attemptCount: best.attempts.count,
            averageFPS: best.averageFPS,
            minimumFPS: best.minimumFPS,
            isNative: isNative, downgrade: downgrade,
            frameRate: frameRate, bitrate: bitrate,
            encodeProfile: best.combo.usesLegacyStack ? nil : .baseline)
    }

    /// 新协议轮测统一按 60 FPS 目标跑，用实测 FPS 反推推荐档；旧协议固定 25 不走这里。
    private static func recommendedFrameRate(for actualFPS: Double) -> ZeehoFrameRate {
        if actualFPS >= 57 { return .fps60 }
        if actualFPS >= 49 { return .fps50 }
        if actualFPS >= 44 { return .fps45 }
        if actualFPS >= 38 { return .fps40 }
        if actualFPS >= 30 { return .fps30 }
        return .fps25
    }

    /// 推荐码率：沿用项目「2.5 Mbit/s @ 25 FPS · 1024×480」的线性公式；小屏不足 12 Mbit 时用自动档。
    private static func recommendedTestBitrate(size: InstrumentFrameSize, frameRate: ZeehoFrameRate) -> ZeehoBitrate {
        let scale = Double(size.width * size.height) / Double(1024 * 480)
        let bits = 2_500_000.0 * Double(frameRate.rawValue) / 25.0 * scale
        let mbit = Int((bits / 1_000_000).rounded())
        guard mbit >= 12 else { return .auto }
        return ZeehoBitrate.allCases
            .filter { $0 != .auto && $0.rawValue <= min(24, mbit) }
            .max(by: { $0.rawValue < $1.rawValue }) ?? .auto
    }

    private func saveZeehoTestResult(_ recommendation: ZeehoTestRecommendation) {
        let defaults = UserDefaults.standard
        defaults.set("\(recommendation.size.width)x\(recommendation.size.height)", forKey: "lastTestedSize")
        var parts = [recommendation.size.description]
        if let model = recommendation.model { parts.append(model) }
        if let huName = recommendation.huName { parts.append(huName) }
        parts.append(CWL("{1}/{2}", [String(recommendation.successCount), String(recommendation.attemptCount)]))
        parts.append(recommendation.combo.title)
        parts.append(recommendation.downgrade ? CWL("降级") : (recommendation.isNative ? CWL("原生") : CWL("可用")))
        defaults.set(parts.joined(separator: " · "), forKey: "lastTestInstrument")
    }

    private func applyZeehoTestRecommendation(_ recommendation: ZeehoTestRecommendation) {
        let defaults = UserDefaults.standard
        // 先写尺寸，再切车型；headUnitOutputChanged 会清掉旧的源画布和旧诊断标签。
        defaults.set("\(recommendation.size.width)x\(recommendation.size.height)", forKey: "lastTestedSize")
        // 只有「极核全系自适应」会真正按组合切协议栈/媒体格式；固定车型会走各自的 profile，
        // 可能和测出来的组合不一致，所以应用时统一切到全系自适应。
        if let index = HeadUnitOutput.menuOrder.firstIndex(of: .zeehoAdaptive) {
            headUnitOutput.selectedSegmentIndex = index
            headUnitOutputChanged()
        }
        zeehoAdaptiveAttemptIndex = recommendation.combo.rawValue
        defaults.set(recommendation.combo.rawValue, forKey: Self.zeehoAdaptiveBestComboKey)
        zeehoAdaptiveSourceSize = recommendation.size
        rememberSizeForCurrentHUName(recommendation.size)
        zeehoAdaptiveAutoMatched = true
        if let frameRate = recommendation.frameRate {
            if let index = ZeehoFrameRate.allCases.firstIndex(of: frameRate) {
                zeehoAE4iFrameRateControl.selectedSegmentIndex = index
                zeehoSEPlusFrameRateControl.selectedSegmentIndex = index
            }
            defaults.set(frameRate.rawValue, forKey: "zeehoAE4iFrameRate")
            defaults.set(frameRate.rawValue, forKey: "zeehoSEPlusFrameRate")
        }
        if let bitrate = recommendation.bitrate {
            if let index = ZeehoBitrate.allCases.firstIndex(of: bitrate) {
                zeehoAE4iBitrateControl.selectedSegmentIndex = index
                zeehoSEPlusBitrateControl.selectedSegmentIndex = index
            }
            defaults.set(bitrate.rawValue, forKey: "zeehoAE4iBitrate")
            defaults.set(bitrate.rawValue, forKey: "zeehoSEPlusBitrate")
        }
        if let profile = recommendation.encodeProfile {
            if let index = ZeehoEncodeProfile.allCases.firstIndex(of: profile) {
                zeehoAE4iEncodeProfileControl.selectedSegmentIndex = index
                zeehoSEPlusEncodeProfileControl.selectedSegmentIndex = index
            }
            defaults.set(profile.rawValue, forKey: "zeehoAE4iEncodeProfile")
            defaults.set(profile.rawValue, forKey: "zeehoSEPlusEncodeProfile")
        }
        let text: String
        if recommendation.combo.usesLegacyStack {
            text = CWL("已应用降级设置（已切到全系自适应 · 旧协议）：{1} · 固定 25 FPS/2.5 Mbit · 稳定 {2}/{3}", [
                recommendation.size.description,
                String(recommendation.successCount), String(recommendation.attemptCount)
            ])
        } else if let frameRate = recommendation.frameRate {
            let bitrate = recommendation.bitrate?.rawValue == ZeehoBitrate.auto.rawValue ? CWL("自动码率")
                : "\(recommendation.bitrate?.rawValue ?? 0) Mbit/s"
            let measured = recommendation.minimumFPS.map { String(format: "%.1f", $0) } ?? CWL("未知")
            text = CWL("已应用推荐设置（已切到全系自适应 · {1}）：{2} · 60 目标最差 {3} → 推荐 {4} FPS · {5} · 稳定 {6}/{7}", [
                recommendation.combo.title, recommendation.size.description, measured,
                String(frameRate.rawValue), bitrate,
                String(recommendation.successCount), String(recommendation.attemptCount)
            ])
        } else {
            text = CWL("已应用推荐设置（已切到全系自适应）：{1} · {2} · 稳定 {3}/{4}", [
                recommendation.combo.title, recommendation.size.description,
                String(recommendation.successCount), String(recommendation.attemptCount)
            ])
        }
        saveZeehoTestResult(recommendation)
        log(text)
        statusLabel.text = text
        updateZeehoStatus(text)
        refreshVideoOutputSummary()
        reloadVisibleSettings()
    }

    // MARK: 唤醒设置

    private func zeehoBleWakeDetail() -> String {
        ZeehoWakeStore.load() == nil ? CWL("未登录") : CWL("已获取密钥")
    }

    fileprivate func zeehoBleWakePage() -> SettingsPageController {
        page(CWL("唤醒设置")) { [unowned self] in
            self.zeehoWakeStatus.font = .preferredFont(forTextStyle: .footnote)
            self.zeehoWakeStatus.textColor = .secondaryLabel
            self.zeehoWakeStatus.numberOfLines = 0
            if self.zeehoWakeStatus.text?.isEmpty != false {
                self.zeehoWakeStatus.text = ZeehoWakeStore.load() == nil
                    ? CWL("先登录极核账号获取这台车的唤醒密钥；只需一次。")
                    : CWL("密钥已保存。关闭官方 App，点「BLE 唤醒并启动投屏」。")
            }
            let automation = SettingsSection(footer: CWL("自动重连、启动 App 自动投屏、蓝牙唤醒 App 都依赖仪表蓝牙：请确认「蓝牙绑定」里绑定的是这台仪表的蓝牙并保持开启。"), [
                .control(CWL("自动重连"), icon: ("arrow.clockwise.circle.fill", .systemGreen), self.autoReconnectSwitch),
                .control(CWL("要求仪表蓝牙也连接"), icon: ("dot.radiowaves.left.and.right", .systemBlue), self.requirementSwitch),
                .control(CWL("启动 App 自动投屏"), icon: ("play.circle.fill", .systemTeal), self.autoStartOnLaunchSwitch),
                .control(CWL("蓝牙唤醒 App"), icon: ("bolt.car.fill", .systemOrange), self.bluetoothWakeSwitch)
            ])
            let wake = SettingsSection(footer: CWL("通过极核账号取这台车的 BLE 唤醒密钥（encryptValue/key），再连仪表 BLE 完成 0x5A→0x5D 握手，解锁 10930。唤醒期间保持 BLE 连接；官方 App 必须先退出。"), [
                .action(CWL("登录极核账号 / 获取唤醒密钥"), icon: ("person.crop.circle.badge.checkmark", .systemBlue)) { [unowned self] in
                    self.presentZeehoWakeLogin()
                },
                .action(CWL("BLE 唤醒并启动投屏"), icon: ("bolt.horizontal.circle.fill", .systemBlue)) { [unowned self] in
                    self.startZeehoBleWake()
                },
                .control(CWL("唤醒后自动启动投屏"), icon: ("play.circle.fill", .systemTeal), self.zeehoWakeAutoStart),
                .info(CWL("密钥状态"), ZeehoWakeStore.load() == nil ? CWL("未获取") : CWL("已保存")),
                .note(self.zeehoWakeStatus)
            ])
            let keepAlive = SettingsSection(footer: CWL("锁屏前请在 iPhone「设置 › 通用 › CarPlay › CarWithin」里打开「锁定时允许 CarPlay」。三种方式可以同时开启，叠加更稳；后台运行会增加耗电。"), [
                .control(CWL("音频（省电）"), icon: ("speaker.wave.2.fill", .systemBlue), self.keepAliveSwitch),
                .control(CWL("画中画（稳定）"), icon: ("pip.fill", .systemIndigo), self.pictureInPictureTiming),
                .control(CWL("定位（耗电）"), icon: ("location.fill", .systemRed), self.locationKeepAliveSwitch)
            ])
            let verify = SettingsSection(footer: CWL("验证绑定会真的唤醒一次仪表：有 B354 服务时用密钥握手确认是不是这台车；没有 B354 会提示该车型不支持。"), [
                .action(CWL("验证蓝牙绑定"), icon: ("checkmark.shield.fill", .systemBlue)) { [unowned self] in
                    self.verifyBluetoothBinding()
                },
                .info(CWL("上次验证"), UserDefaults.standard.string(forKey: "zeehoBindingVerifyResult") ?? CWL("未验证"))
            ])
            return [automation, wake, verify, keepAlive]
        }
    }

    private func presentZeehoWakeLogin() {
        let alert = UIAlertController(title: CWL("登录极核账号"), message: CWL("输入手机号获取验证码；登录后自动读取这台车的唤醒密钥。"), preferredStyle: .alert)
        alert.addTextField {
            $0.placeholder = CWL("手机号")
            $0.keyboardType = .phonePad
            $0.textContentType = .telephoneNumber
        }
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        if let saved = UserDefaults.standard.string(forKey: "zeehoManualAccessToken"), !saved.isEmpty {
            alert.addAction(UIAlertAction(title: CWL("用已保存的 token"), style: .default) { [weak self] _ in
                guard let self else { return }
                let userId = UserDefaults.standard.string(forKey: "zeehoLoginUserId") ?? ""
                self.zeehoWakeStatus.text = CWL("正在用已保存的 token 读取车辆…")
                self.loadZeehoVehicles(token: saved, userId: userId)
            })
        }
        alert.addAction(UIAlertAction(title: CWL("发送验证码"), style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let phone = (alert?.textFields?.first?.text ?? "").filter { $0.isNumber }
            guard phone.count >= 11 else {
                self.alert(CWL("手机号不对"), CWL("请输入 11 位手机号。"))
                return
            }
            self.zeehoWakeStatus.text = CWL("正在发送验证码…")
            ZeehoNativeLoginAPI.sendCode(phone: phone) { result in
                DispatchQueue.main.async {
                    switch result {
                    case .success:
                        self.presentZeehoCodePrompt(phone: phone)
                    case .failure(let error):
                        self.zeehoWakeStatus.text = CWL("发送验证码失败：") + error.localizedDescription
                        self.alert(CWL("发送失败"), error.localizedDescription)
                    }
                }
            }
        })
        (settingsNavigation ?? self).present(alert, animated: true)
    }

    private func presentZeehoCodePrompt(phone: String) {
        let alert = UIAlertController(title: CWL("输入验证码"), message: CWL("验证码已发到 {1}", [phone]), preferredStyle: .alert)
        alert.addTextField {
            $0.placeholder = CWL("短信验证码")
            $0.keyboardType = .numberPad
            $0.textContentType = .oneTimeCode
        }
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: CWL("登录"), style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let code = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !code.isEmpty else { return }
            self.zeehoWakeStatus.text = CWL("正在登录…")
            ZeehoNativeLoginAPI.login(phone: phone, code: code) { result in
                DispatchQueue.main.async {
                    switch result {
                    case .success(let session):
                        UserDefaults.standard.set(session.userId, forKey: "zeehoLoginUserId")
                        self.zeehoWakeStatus.text = CWL("登录成功，正在读取车辆…")
                        UserDefaults.standard.set(session.token, forKey: "zeehoManualAccessToken")
                        self.loadZeehoVehicles(token: session.token, userId: session.userId)
                    case .failure(let error):
                        self.log(CWL("极核登录失败：") + error.localizedDescription)
                        self.zeehoWakeStatus.text = CWL("登录失败：") + error.localizedDescription
                        let brief = error.localizedDescription.components(separatedBy: "\n").first
                            ?? error.localizedDescription
                        let tip = UIAlertController(title: CWL("登录失败"),
                            message: brief + "\n" + CWL("（完整结构已写入诊断日志）"),
                            preferredStyle: .alert)
                        tip.addAction(UIAlertAction(title: CWL("好"), style: .cancel))
                        tip.addAction(UIAlertAction(title: CWL("手动填入 token"), style: .default) { [weak self] _ in
                            self?.presentManualTokenPrompt()
                        })
                        (self.settingsNavigation ?? self).present(tip, animated: true)
                    }
                }
            }
        })
        (settingsNavigation ?? self).present(alert, animated: true)
    }

    /// 用 token 读取车辆列表并继续读取唤醒材料（登录成功或手动填入 token 共用）。
    private func loadZeehoVehicles(token: String, userId: String) {
        ZeehoNativeLoginAPI.vehicles(token: token, userId: userId) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let vehicles):
                    self.presentZeehoVehiclePicker(vehicles: vehicles,
                                                   session: ZeehoNativeLoginAPI.Session(token: token, userId: userId))
                case .failure(let error):
                    self.zeehoWakeStatus.text = CWL("读取车辆失败：") + error.localizedDescription
                    self.alert(CWL("读取车辆失败"), error.localizedDescription)
                }
            }
        }
    }

    /// 登录拿不到 token 时的兜底：手动粘贴 access_token。
    private func presentManualTokenPrompt() {
        let alert = UIAlertController(title: CWL("手动填入 access_token"),
            message: CWL("从官方 App 抓包得到 access_token 后粘贴到这里；只用于读取车辆和唤醒密钥。"),
            preferredStyle: .alert)
        alert.addTextField {
            $0.placeholder = "access_token"
            $0.autocapitalizationType = .none
            $0.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: CWL("使用"), style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let token = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { return }
            UserDefaults.standard.set(token, forKey: "zeehoManualAccessToken")
            let userId = UserDefaults.standard.string(forKey: "zeehoLoginUserId") ?? ""
            self.zeehoWakeStatus.text = CWL("正在用填入的 token 读取车辆…")
            self.loadZeehoVehicles(token: token, userId: userId)
        })
        (settingsNavigation ?? self).present(alert, animated: true)
    }

    private func presentZeehoVehiclePicker(vehicles: [ZeehoNativeLoginAPI.Vehicle], session: ZeehoNativeLoginAPI.Session) {
        guard !vehicles.isEmpty else {
            alert(CWL("没有找到车辆"), CWL("这个账号下没有可用的极核车辆。"))
            return
        }
        let pick: (ZeehoNativeLoginAPI.Vehicle) -> Void = { [weak self] vehicle in
            guard let self else { return }
            UserDefaults.standard.set(vehicle.vin, forKey: "zeehoVehicleVin")
            UserDefaults.standard.set(vehicle.name, forKey: "zeehoVehicleName")
            self.zeehoWakeStatus.text = CWL("正在读取 {1} 的唤醒密钥…", [vehicle.name])
            ZeehoNativeLoginAPI.detail(token: session.token, userId: session.userId, vin: vehicle.vin) { result in
                DispatchQueue.main.async {
                    switch result {
                    case .success(let detail):
                        guard let material = ZeehoNativeLoginAPI.material(from: detail) else {
                            self.zeehoWakeStatus.text = CWL("车辆详情里没有唤醒材料")
                            self.alert(CWL("没有唤醒材料"), CWL("车辆详情缺少 encryptValue/key，可能这台车不支持 BLE 唤醒。"))
                            return
                        }
                        ZeehoWakeStore.save(token: material.token, key: material.key, hmiAddress: material.hmiAddress)
                        self.zeehoWakeStatus.text = CWL("密钥已保存（{1}），可以点「BLE 唤醒并启动投屏」。", [vehicle.name])
                        self.reloadVisibleSettings()
                        self.alert(CWL("已获取密钥"), CWL("已保存 {1} 的唤醒密钥。关闭官方 App 后，点「BLE 唤醒并启动投屏」。", [vehicle.name]))
                    case .failure(let error):
                        self.zeehoWakeStatus.text = CWL("读取车辆详情失败：") + error.localizedDescription
                        self.alert(CWL("读取失败"), error.localizedDescription)
                    }
                }
            }
        }
        if vehicles.count == 1 {
            pick(vehicles[0]); return
        }
        let sheet = UIAlertController(title: CWL("选择车辆"), message: nil, preferredStyle: .actionSheet)
        for vehicle in vehicles {
            sheet.addAction(UIAlertAction(title: "\(vehicle.name) · \(vehicle.vin)", style: .default) { _ in pick(vehicle) })
        }
        sheet.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = (settingsNavigation ?? self).view
            popover.sourceRect = CGRect(x: 1, y: 1, width: 1, height: 1)
        }
        (settingsNavigation ?? self).present(sheet, animated: true)
    }

    private func startZeehoBleWake() {
        guard let material = ZeehoWakeStore.load() else {
            alert(CWL("还没有唤醒密钥"), CWL("先点「登录极核账号 / 获取唤醒密钥」，登录一次即可。"))
            return
        }
        zeehoBleWake?.stop()
        // 自动启动的 BLE 连接先让出来，否则仪表 BLE 已被连上，唤醒扫描不到。
        VehicleAutoStartManager.shared.releaseForWake()
        let wake = ZeehoBleWake(token: material.token, key: material.key)
        zeehoBleWake = wake
        zeehoWakeStatus.text = CWL("正在扫描仪表 BLE…")
        wake.onLog = { [weak self] message in
            guard let self else { return }
            self.log(CWL("[BLE] ") + message)
            self.zeehoWakeStatus.text = message
        }
        wake.onReady = { [weak self] in
            guard let self else { return }
            self.zeehoWakeStatus.text = CWL("BLE 唤醒成功，10930 已解锁；保持连接中。")
            self.log(CWL("唤醒设置成功，已解锁 10930"))
            if self.zeehoWakeAutoStart.isOn, !self.running, !self.waitingForNetwork {
                let automatic = self.autoWakeStartPending
                self.autoWakeStartPending = false
                if automatic { self.performingAutoStart = true }
                self.toggleReceiver()
                if automatic { self.performingAutoStart = false }
            }
        }
        wake.onFailure = { [weak self] reason in
            guard let self else { return }
            self.autoWakeStartPending = false
            let snap = VehicleAutoStartManager.shared.snapshot
            self.zeehoWakeStatus.text = CWL("BLE 唤醒失败：") + reason
            self.log(CWL("唤醒设置失败：{1}（蓝牙={2} 绑定={3}）",
                         [reason, snap.bleConnected ? CWL("已连接") : CWL("未连接"),
                          snap.boundBLEName ?? CWL("无")]))
            // 唤醒失败就把 BLE 交还自动启动，别让仪表蓝牙一直悬着。
            VehicleAutoStartManager.shared.resumeAfterWake()
        }
        wake.start()
    }

    fileprivate func zeehoScreenProbePage() -> SettingsPageController {
        page(CWL("屏幕启动诊断")) { [unowned self] in
            [
                SettingsSection(footer: CWL("抓“仪表屏幕亮起”时 PXC/BLE 到底发了什么：屏幕关着 → 启动投屏 → 等 15 秒 → 屏幕亮起后点「屏幕已亮」→ 画面出来后点「画面已出」→ 保存抓包。"), [
                    .action(CWL("开始记录屏幕启动"), icon: ("record.circle", .systemRed)) { [unowned self] in
                        self.markZeehoScreenEvent(CWL("开始记录"))
                    },
                    .action(CWL("标记：屏幕已亮"), icon: ("sun.max.fill", .systemYellow)) { [unowned self] in
                        self.markZeehoScreenEvent(CWL("屏幕已亮"))
                    },
                    .action(CWL("标记：画面已出"), icon: ("checkmark.circle.fill", .systemGreen)) { [unowned self] in
                        self.markZeehoScreenEvent(CWL("画面已出"))
                    },
                    .action(CWL("保存当前抓包"), icon: ("square.and.arrow.down.fill", .systemBlue)) { [unowned self] in
                        self.saveZeehoScreenTrace()
                    }
                ])
            ]
        }
    }

    private func markZeehoScreenEvent(_ name: String) {
        let marker = CWL("屏幕启动诊断：") + name
        log(marker)
        ProtocolTrace.shared.record(direction: "MARK", port: 0, data: Data(marker.utf8))
        statusLabel.text = marker
    }

    private func saveZeehoScreenTrace() {
        guard let url = ProtocolTrace.shared.saveNow(CWL("屏幕启动诊断")) else {
            alert(CWL("没有可保存的抓包"), CWL("先启动投屏，等屏幕亮起并点标记，再保存。"))
            return
        }
        log(CWL("屏幕启动抓包已保存：") + url.lastPathComponent)
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        (settingsNavigation ?? self).present(activity, animated: true)
    }

    // MARK: 识别辅助

    private static func inferredSize(forHUName name: String) -> InstrumentFrameSize? {
        if name.hasPrefix("CFDL29-F200") { return InstrumentFrameSize(width: 2048, height: 968) }
        if name.hasPrefix("CFDL29-FE4V") { return InstrumentFrameSize(width: 1600, height: 770) }
        if name.hasPrefix("CFDL29-FB71") { return InstrumentFrameSize(width: 1024, height: 484) }
        return nil
    }

    private static func nativeNewStack(huName: String?, size: InstrumentFrameSize) -> Bool {
        if let name = huName {
            if name.hasPrefix("CFDL29-F200") { return true }
            if name.hasPrefix("CFDL29-FE4V") || name.hasPrefix("CFDL29-FB71") { return false }
            if name.range(of: "^(ZEEHO-[A-Fa-f0-9]{6}|CFDL[0-9]{2}-[A-Fa-f0-9]{4})$", options: .regularExpression) != nil { return true }
        }
        if size.width >= 1800 || (size.width == 1024 && size.height == 600) { return true }
        if size.width == 1600 || (size.width == 1024 && size.height == 484) { return false }
        return true
    }

    /// 主页「后台保活」行的副标题：列出当前开启的保活方式。
    private func backgroundSurvivalDetail() -> String {
        var parts: [String] = []
        if keepAliveSwitch.isOn { parts.append(CWL("音频")) }
        if pictureInPictureTiming.selectedSegmentIndex != 0 { parts.append(CWL("画中画")) }
        if locationKeepAliveSwitch.isOn { parts.append(CWL("定位")) }
        return parts.isEmpty ? CWL("未开启") : parts.joined(separator: " + ")
    }

    /// 后台保活：音频 / 画中画 / 定位三种方式，可同时开启。
    fileprivate func backgroundPage() -> SettingsPageController {
        page(CWL("后台保活")) { [unowned self] in
            [
                SettingsSection(footer: CWL("锁屏前请在 iPhone「设置 › 通用 › CarPlay › CarWithin」里打开「锁定时允许 CarPlay」。三种方式可以同时开启，叠加更稳；后台运行会增加耗电。自动启动在「蓝牙绑定」页设置。"), [
                    .control(CWL("音频（省电）"), icon: ("speaker.wave.2.fill", .systemBlue), keepAliveSwitch),
                    .control(CWL("画中画（稳定）"), icon: ("pip.fill", .systemIndigo), pictureInPictureTiming),
                    .control(CWL("定位（耗电）"), icon: ("location.fill", .systemRed), locationKeepAliveSwitch)
                ])
            ]
        }
    }

    fileprivate func headUnitPage() -> SettingsPageController {
        page(CWL("输出设置")) { [unowned self] in
            let intro: [SettingsSection] = self.outputMode.zeehoProfile == nil ? [] : [self.openingAnimationSection()]
            return intro + self.headUnitSections()
        }
    }

    /// 开场动画放在「输出设置」里，不再单开一级菜单。
    private func openingAnimationSection() -> SettingsSection {
        SettingsSection([
            .page(CWL("开场动画"), icon: ("film.fill", .systemPink),
                  detail: { OpeningAnimationSettings.mode.title }) {
                OpeningAnimationSettingsController()
            }
        ])
    }

    /// 输出设置页原有内容，按当前车型给出分区。
    private func headUnitSections() -> [SettingsSection] {
            switch outputMode {
            case .browser: return browserOutputSections()
            case .carLife: return carLifeOutputSections()
            case .airPlay: return airPlayOutputSections()
            case .tailing: return tailingOutputSections()
            case .zeeho, .zeehoAE4i, .zeehoSEPlus, .zeehoAE2, .zeehoAdaptive, .zeehoAE4Max25, .zeehoAE5iPro, .zeehoAE4Pro, .zeehoAE8, .zeehoAE6:
                let name: String
                switch outputMode {
                case .zeehoAE2: name = "极核 AE2 Pro 5 寸"
                case .zeehoSEPlus: name = "极核 AE4 SE+ 升级版 5/5.5 寸"
                case .zeehoAE4i: name = CWL("极核二代屏（自适应）")
                case .zeehoAE6: name = CWL("极核 AE6")
                case .zeehoAE4Max25: name = CWL("极核 AE4 MAX（2025）6.2 寸")
                case .zeehoAdaptive: name = CWL("极核全系自适应")
                case .zeehoAE5iPro: name = CWL("极核 AE5i Pro（2025）")
                case .zeehoAE4Pro: name = CWL("极核 AE4 Pro（2025）")
                case .zeehoAE8: name = CWL("极核 AE8 MY25")
                default: name = CWL("极核一代屏（自适应）")
                }
                var rows: [SettingsRow] = []
                rows.append(.control(CWL("媒体格式"), icon: ("film", .systemTeal), zeehoFormatControl))
                rows.append(.control("自动查找仪表 IP", icon: ("network", .systemBlue), outputMode == .zeehoSEPlus ? zeehoSEPlusAutomaticSwitch : zeeho62AutomaticSwitch))
                if outputMode == .zeehoSEPlus {
                    rows.append(.control(CWL("仪表目标帧率"), icon: ("gauge.with.dots.needle.67percent", .systemGreen), zeehoSEPlusFrameRateControl))
                    rows.append(.control("CarPlay 画面", icon: ("aspectratio", .systemGreen), zeehoSEPlusCanvasControl))
                    rows.append(.control(CWL("编码码率"), icon: ("speedometer", .systemOrange), zeehoSEPlusBitrateControl))
                    rows.append(.control(CWL("编码档位"), icon: ("film", .systemIndigo), zeehoSEPlusEncodeProfileControl))
                    rows.append(.info(CWL("当前编码参数"), "\(selectedZeehoSEPlusBitrate.title) · \(selectedZeehoSEPlusEncodeProfile.title)"))
                    rows.append(.control("视频发送方式", icon: ("film", .systemIndigo), zeehoSEPlusVideoModeControl))
                    rows.append(.info("当前发送方式", selectedZeehoVideoMode.title))
                    rows.append(.info(CWL("使用说明"), "全宽适合本机 1600×770 仪表。直传兼容性待实测，黑屏时改回兼容转码。25 FPS 或启用 BMS 卡片时自动使用转码。锁屏时暂停手机预览，后台保持需开启。"))
                } else if outputMode.supportsZeehoEncodingControls {
                    rows.append(.control(CWL("仪表目标帧率"), icon: ("gauge.with.dots.needle.67percent", .systemGreen), zeehoAE4iFrameRateControl))
                    rows.append(.control(CWL("编码码率"), icon: ("speedometer", .systemOrange), zeehoAE4iBitrateControl))
                    rows.append(.control(CWL("编码档位"), icon: ("film", .systemIndigo), zeehoAE4iEncodeProfileControl))
                    rows.append(.info(CWL("当前参数"), "\(selectedZeehoAE4iFrameRate.rawValue) FPS · \(selectedZeehoAE4iBitrate.title) · \(selectedZeehoAE4iEncodeProfile.title)"))
                    rows.append(.info(CWL("画面提示"), CWL("画面卡顿可适当降低帧率；网络不稳时优先 25/30 FPS。")))
                } else {
                    rows.append(.info(CWL("帧率与编码"), CWL("该型号固定 25 FPS / Baseline，不支持在 App 内调节")))
                }
                if usesAutomaticZeehoAddress {
                    rows.append(.info("仪表 IP", "连接时自动匹配，结果见日志"))
                } else {
                    rows.append(.field(CWL("仪表 IP 地址"), activeZeehoAddressField, placeholder: "192.168.0.1"))
                }
                if !running, !waitingForNetwork, !testingCasting, !diagnosticComboRunning {
                    rows.append(.action(CWL("扫描极核仪表（Bonjour）"), icon: ("dot.radiowaves.left.and.right", .systemBlue)) { [unowned self] in
                        self.scanZeehoDashes()
                    })
                }
                if let caps = UserDefaults.standard.string(forKey: ZeehoCapabilities.defaultsKey), !caps.isEmpty {
                    rows.append(.info(CWL("上次极核仪表能力"), caps))
                }
                var meterText = [meterName, meterSizeText].compactMap { $0 }.joined(separator: " · ")
                if let recognized = recognizedZeehoModel { meterText += " · 识别：" + recognized }
                rows.append(.info(CWL("本机仪表"), meterText.isEmpty ? "-" : meterText))
                rows.append(.note(zeehoStatus))
                return [SettingsSection(name, footer: CWL("先在 CarWithin 点“启动本机 CarPlay”。若仪表没出画，保持 CarWithin 运行，再去极核 APP 打开仪表投屏导航。仪表出画后立刻切回或划掉极核 APP。声音由 iPhone 或蓝牙输出。"), rows)]
            case .cfmoto5, .cfmoto62:
                var cfmotoRows: [SettingsRow] = [
                    .field(CWL("仪表 IP 地址"), cfmotoAddressField, placeholder: "留空尝试 .1"),
                    .control(CWL("编码码率"), icon: ("speedometer", .systemOrange), cfmotoBitrateControl),
                    .control(CWL("编码档位"), icon: ("film", .systemIndigo), cfmotoEncodeProfileControl),
                    .info(CWL("当前参数"), "\(selectedCfmotoBitrate.title) · \(selectedCfmotoEncodeProfile.title)"),
                    .note(cfmotoStatus)
                ]
                return [SettingsSection(headUnitOutput.selectedTitle, footer: "iPhone 加入春风仪表 Wi-Fi 并开启仪表投屏，TCP 10920/10921/10922，探测 10930。留空 IP 时尝试同网段 .1，失败请填写实际仪表 IP。帧率由仪表协议决定。", cfmotoRows)]
            case .ninebot, .ninebotSeven, .ninebot43:
                let fiveInch = outputMode == .ninebot
                let startup = ninebotInstructions
                let keepOfficialApp = fiveInch
                    ? CWL("没有画面时，保持 CarWithin 运行，再到九号出行开启投屏导航。仪表出画后，可尝试从多任务界面划掉九号出行；若仪表随之退出投屏，则该型号需要保留官方会话。")
                    : CWL("九号出行必须保留在后台，不能从多任务界面划掉。切换 App 前请打开「锁屏与后台继续运行」。")
                var instructions: [SettingsRow] = [
                    .guide(CWL("启动顺序"), icon: ("play.circle", .systemBlue), startup),
                    .guide(fiveInch ? CWL("没有画面时") : CWL("九号出行需保留后台"),
                           icon: ("info.circle", .systemBlue), keepOfficialApp)
                ]
                if fiveInch {
                    instructions.append(.guide(CWL("端口被占用"), icon: ("exclamationmark.triangle", .systemOrange),
                        CWL("若提示 UDP 5012 被占用，先停止 CarWithin，退出九号出行投屏导航及其他投屏 App，再按上面的顺序重试。")))
                }
                return [
                    SettingsSection(headUnitOutput.selectedTitle, [
                        .field(CWL("仪表 IP 地址"), activeNinebotAddressField, placeholder: outputMode == .ninebot43 ? "192.168.169.1" : "192.168.1.1"),
                        .info(CWL("帧率与编码"), CWL("九号由仪表协议固定（5 寸 848×480@30、7 寸 1024×600@25），不支持调节")),
                        .note(ninebotStatus)
                    ]),
                    SettingsSection(CWL("使用说明"), instructions)
                ]
            default:
                guard let profile = outputMode.motorcycleProfile else { return [] }
                var rows: [SettingsRow] = [.info(CWL("仪表画面"), profile.detail),
                    .field(CWL("仪表 IP 地址"), motorcycleAddressField, placeholder: profile.defaultAddress.isEmpty ? CWL("留空自动查找") : profile.defaultAddress), .note(motorcycleStatus)]
                if profile.transport == .erya {
                    rows.append(.field(CWL("画面 TCP 端口"), eryaVideoPortField, placeholder: "11111"))
                    rows.append(.field(CWL("控制 TCP 端口"), eryaControlPortField, placeholder: "11113"))
                }
                if profile.transport == .thinkerRide {
                    let name = UserDefaults.standard.string(forKey: motorcycleBluetoothKey + "-name") ?? CWL("尚未选择")
                    rows.append(.info(CWL("仪表蓝牙"), name))
                    rows.append(.action(CWL("扫描并选择仪表蓝牙"), icon: ("antenna.radiowaves.left.and.right", .systemBlue)) { [unowned self] in
                        self.scanMotorcycleBluetooth()
                    })
                }
                rows.append(.info(CWL("帧率与编码"), CWL("该车型由仪表协议协商决定，不支持在 App 内调节")))
                return [SettingsSection(profile.title, footer: profile.instructions, rows)]
            }
    }

    private func airPlayOutputSections() -> [SettingsSection] {
        [
            SettingsSection(CWL("AirPlay（实验）"), footer: CWL("在主界面的 AirPlay 连接卡选择设备。画面有缓冲，触控在 iPhone 上操作，声音沿用 iPhone 或车机蓝牙。"), [
                .field(CWL("播放端口"), videoOutputPortField),
                .note(airPlayStatus)
            ])
        ]
    }

    private func prepareExternalOutput(configuration: ReceiverConfiguration) {
        if configuration.zeehoAddress != nil { updateZeehoStatus(CWL("正在连接极核仪表…")) }
        if configuration.motorcycleProfile != nil { updateMotorcycleStatus(CWL("正在连接摩托车仪表…")) }
        if configuration.cfmotoProfile != nil { updateCfmotoStatus("正在推流到春风仪表…") }
        if configuration.ninebotAddress != nil { updateNinebotStatus(CWL("正在连接九号仪表…")) }
        if configuration.tailingAddress != nil { updateTailingStatus(CWL("正在连接台铃仪表…")) }
        if configuration.carLifeEnabled {
            updateCarLifeStatus(CWL("正在等待车机连接…"))
        }
        guard let id = configuration.airPlayStreamID, let port = configuration.videoOutputPort else { return }
        airPlayStreamID = id
        airPlayStreamURL = URL(string: "http://\(configuration.address):\(port)/airplay/\(id.uuidString)/master.m3u8")
        updateAirPlayStatus(CWL("正在准备直播画面…"))
    }

    private var airPlaySourceIsStale: Bool {
        guard let last = airPlayLastVideoAt else { return false }
        return ProcessInfo.processInfo.systemUptime - last >= 10
    }

    private func retryAirPlayTransport() {
        guard running, outputMode == .airPlay else { return }
        if airPlaySourceIsStale {
            // Reloading old HLS segments cannot restore the CarPlay producer.
            restartCarPlay(reason: CWL("AirPlay 长时间未收到新画面，重新建立 CarPlay 会话"))
        } else {
            startAirPlayTransport()
        }
    }

    private func startAirPlayTransport() {
        guard airPlayReady, let url = airPlayStreamURL else { return }
        let player: AVPlayer
        if let existing = airPlayPlayer {
            player = existing
        } else {
            // Local video stays on the CarPlay surface. Each session owns its player.
            player = AVPlayer()
            player.allowsExternalPlayback = true
            player.usesExternalPlaybackWhileExternalScreenIsActive = true
            airPlayRouteObservation = player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in self?.refreshAirPlayPlaybackStatus() }
            }
            airPlayPlayer = player
        }
        // Replacing an item must also discard observations of that item's wait state.
        airPlayItemObservation = nil
        airPlayTimeObservation = nil
        airPlayWaitingSince = nil
        let item = AVPlayerItem(url: url)
        if airPlayHealthTimer == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refreshAirPlayPlaybackStatus() }
            RunLoop.main.add(timer, forMode: .common)
            airPlayHealthTimer = timer
        }
        #if DEBUG
        airPlayDiagnostic = ""
        log(CWL("AirPlay HLS 已就绪：{1}", [String(describing: url.absoluteString)]))
        #endif
        airPlayTimeObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in self?.refreshAirPlayPlaybackStatus() }
        }
        airPlayItemObservation = item.observe(\.status, options: [.new]) { [weak self, weak item] _, _ in
            DispatchQueue.main.async { [weak self, weak item] in
                guard let self, let item, self.airPlayPlayer?.currentItem === item else { return }
                self.refreshAirPlayPlaybackStatus()
            }
        }
        player.replaceCurrentItem(with: item)
        player.play()
        refreshAirPlayPlaybackStatus()
    }

    @objc private func airPlayAudioRouteChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshAirPlayPlaybackStatus()
            self.log("当前声音路由：\(self.audioRouteDescription)")
            self.reloadVisibleSettings()
        }
    }

    private func refreshAirPlayPlaybackStatus() {
        guard running, outputMode == .airPlay, airPlayReady, let player = airPlayPlayer,
              let item = player.currentItem else { return }
        #if DEBUG
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map { "\($0.portType.rawValue)/\($0.portName)" }.joined(separator: ", ")
        let error = item.error as NSError?
        let errorDetail = error.map { "\($0.domain)(\($0.code)) \($0.localizedDescription)" } ?? "–"
        let diagnostic = CWL("AirPlay 播放器：item={1} time={2} 外部视频={3} 路由={4} 等待={5} 错误={6}", [String(describing: item.status.rawValue), String(describing: player.timeControlStatus.rawValue), String(describing: player.isExternalPlaybackActive), String(describing: outputs), String(describing: player.reasonForWaitingToPlay?.rawValue ?? "–"), String(describing: errorDetail)])
        if diagnostic != airPlayDiagnostic { airPlayDiagnostic = diagnostic; log(diagnostic) }
        #endif
        let now = ProcessInfo.processInfo.systemUptime
        if player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            if airPlayWaitingSince == nil { airPlayWaitingSince = now }
        } else { airPlayWaitingSince = nil }
        let prolongedWait = airPlayWaitingSince.map { now - $0 >= 10 } ?? false
        let sourceStale = airPlaySourceIsStale
        if sourceStale != airPlaySourceWasStale {
            airPlaySourceWasStale = sourceStale
            log(sourceStale ? CWL("已超过 10 秒未收到新画面，可重试连接 CarPlay。") : CWL("AirPlay 已恢复接收新画面。"))
        }
        let paused = item.status == .readyToPlay && player.timeControlStatus == .paused
        airPlayRetryButton.isHidden = item.status != .failed && !sourceStale && !prolongedWait && !paused
        if sourceStale {
            updateAirPlayStatus(CWL("已超过 10 秒未收到新画面，可重试连接 CarPlay。"))
            return
        }
        if item.status == .failed {
            updateAirPlayStatus(CWL("AirPlay 画面加载失败，可以重试。"))
            return
        }
        if player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            updateAirPlayStatus(prolongedWait ? CWL("AirPlay 缓冲时间较长，可以重试。") : CWL("AirPlay 正在缓冲画面…"))
            return
        }
        if paused {
            updateAirPlayStatus(CWL("AirPlay 已暂停，可以重试。"))
            return
        }
        let defaults = UserDefaults.standard
        if player.isExternalPlaybackActive {
            let route = AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }
            if let name = route?.portName, !name.isEmpty {
                defaults.set(name, forKey: Self.lastAirPlayDeviceKey)
                updateAirPlayStatus(CWL("正在投放到 {1}", [String(describing: name)]))
            } else {
                updateAirPlayStatus(CWL("正在通过 AirPlay 投放"))
            }
        } else if let previous = defaults.string(forKey: Self.lastAirPlayDeviceKey) {
            updateAirPlayStatus(CWL("上次设备：{1}", [String(describing: previous)]))
        } else {
            updateAirPlayStatus(CWL("画面已就绪，可选择设备。"))
        }
    }

    private func tailingOutputSections() -> [SettingsSection] {
        [
            SettingsSection(CWL("台铃 4.3 寸"), footer: CWL("适用于 TL-DASH-V2 仪表。iPhone 加入仪表 Wi-Fi，在「Wi-Fi 与网络」填写该网络信息；开启仪表投屏后启动 CarPlay。请先退出其他投屏 App。"), [
                .field(CWL("仪表 IP 地址"), tailingAddressField, placeholder: "192.168.1.1")
            ]),
            SettingsSection(footer: CWL("仪表输出固定为 480×272、JPEG，最高 20 FPS。本机 CarPlay 使用 H.264、960×544、30 FPS。声音由 iPhone／蓝牙输出；仪表不回传触控。"), [.note(tailingStatus)])
        ]
    }

    private func carLifeOutputSections() -> [SettingsSection] {
        [
            SettingsSection("CarLife", footer: CWL("车机与 iPhone 连同一个 Wi-Fi，打开车机上的 CarLife 后启动 CarPlay。使用 H.264，最高 1080p、30 FPS。"), [
                .field(CWL("车机 IP 地址"), carLifeAddressField, placeholder: CWL("留空自动发现"))
            ]),
            SettingsSection(CWL("连接状态"), footer: CWL("CarLife 传输画面和触控，声音走 iPhone 与车机的蓝牙。"), [.note(carLifeStatus)])
        ]
    }

    private func browserOutputSections() -> [SettingsSection] {
        let controls: [SettingsRow] = [
            .control(CWL("局域网接收页"), icon: ("globe", .systemTeal), videoOutputSwitch)
        ]
        let footer = videoOutputSwitch.isOn ? nil : CWL("开启后，同一局域网的浏览器可以查看并触控 CarPlay。")
        let browser = SettingsSection(footer: footer, controls)
        guard videoOutputSwitch.isOn else { return [browser] }
        var httpRows: [SettingsRow] = [.field(CWL("HTTP 端口"), videoOutputPortField), browserAddressRow(secure: false)]
        httpRows.append(.action(CWL("刷新地址"), icon: ("arrow.clockwise", .systemBlue)) { [unowned self] in
                self.refreshNetworkAddresses()
                self.reloadVisibleSettings()
            })
        httpRows.append(.action(CWL("在本机浏览器打开")) { [unowned self] in
            guard self.running, let url = self.localBrowserURL else {
                self.alert(CWL("请先启动 CarPlay"), CWL("启动后就可以在本机浏览器查看画面。"))
                return
            }
            UIApplication.shared.open(url)
        })
        return [
            browser,
            SettingsSection(CWL("HTTP · 兼容模式"), httpRows),
            SettingsSection(CWL("高级"), footer: CWL("浏览器性能默认自动。低延迟频繁跳帧时会回到兼容模式。"), [
                .control(CWL("浏览器性能"), icon: ("speedometer", .systemBlue), performanceControl),
                .control(CWL("显示触摸点"), icon: ("hand.tap.fill", .systemOrange), showTouchesSwitch)
            ])
        ]
    }

    @objc private func httpsModeChanged() {
        guard !running else { httpsMode.selectedSegmentIndex = HTTPSConfiguration.mode.rawValue; return }
        HTTPSConfiguration.mode = HTTPSConfiguration.Mode(rawValue: httpsMode.selectedSegmentIndex) ?? .local
        refreshVideoOutputSummary(); reloadVisibleSettings()
    }

    @objc private func saveHTTPSFields() {
        guard !running else { return }
        let input = httpsDomainField.text ?? ""
        if let domain = HTTPSConfiguration.normalizedDomain(input) {
            HTTPSConfiguration.domain = domain
        } else if input.isEmpty { HTTPSConfiguration.domain = "" }
        else { httpsStatus.text = CWL("域名格式应为 name.duckdns.org，不包含协议或端口。"); return }
        do {
            try HTTPSConfiguration.saveSecret(Data((httpsTokenField.text ?? "").utf8), name: "duckToken")
            httpsStatus.text = CWL("配置已保存，停止并重新启动 CarPlay 后使用新证书或地址。")
        } catch { httpsStatus.text = CWL("无法安全保存 Token，请重试。") }
        refreshVideoOutputSummary()
    }

    fileprivate func httpsSettingsPage() -> SettingsPageController {
        let controller = page(CWL("HTTPS 设置")) { [unowned self] in
            self.httpsMode.isEnabled = !self.running
            self.httpsDomainField.isEnabled = !self.running
            self.httpsTokenField.isEnabled = !self.running
            var sections = [SettingsSection(CWL("地址与证书"), footer: self.editingLockedFooter ?? CWL("本地 IP 和 sslip.io 使用这台设备的本地根证书。DuckDNS 可使用自行申请的公开 CA 证书。"), [
                .control(CWL("地址方案"), icon: ("globe", .systemTeal), self.httpsMode),
                .field(CWL("HTTPS 端口"), self.secureVideoOutputPortField), self.browserAddressRow(secure: true)
            ])]
            switch HTTPSConfiguration.mode {
            case .local:
                sections.append(SettingsSection(footer: CWL("在接收设备的 HTTP 页面点「配置 HTTPS」，安装并信任本机根证书。"), [
                    .page(CWL("证书安装说明"), icon: ("doc.text", .systemBlue)) { [unowned self] in self.httpsHelpPage() }
                ]))
            case .sslip:
                sections.append(SettingsSection(footer: CWL("地址根据手机当前 IP 自动生成，无需账号；DNS 解析需要网络。仍需在接收设备信任本机根证书。只改变域名，不保证绕过特斯拉的私网限制。"), [
                    .page(CWL("证书安装说明"), icon: ("doc.text", .systemBlue)) { [unowned self] in self.httpsHelpPage() }
                ]))
            case .duckDNS:
                sections.append(SettingsSection("DuckDNS", footer: CWL("先在 duckdns.org 注册自己的域名。Token 可修改账号中的域名，请像密码一样保管；仅保存在本机 Keychain。此处将域名指向当前局域网地址，不开放公网端口。"), [
                    .externalLink(CWL("注册或管理域名"), icon: ("link", .systemBlue)) { UIApplication.shared.open(URL(string: "https://www.duckdns.org")!) },
                    .field(CWL("域名"), self.httpsDomainField, placeholder: "name.duckdns.org"),
                    .field("Token", self.httpsTokenField),
                    .action(CWL("更新到当前 IP")) { [unowned self] in self.updateDuckDNS() }
                ]))
                sections.append(SettingsSection(CWL("受信任证书"), footer: CWL("使用 ACME DNS-01 等方式在外部申请该域名的公开证书，导出包含私钥与完整证书链的 P12 后导入。当前不自动签发或续期；到期后需重新导入。仅在本机受信任不能保证车机信任；域名和证书也不能保证绕过车机的私网限制。"), [
                    .action(CWL("导入 P12 证书")) { [unowned self] in self.chooseHTTPSCertificate() },
                    .info(CWL("证书文件"), (try? HTTPSConfiguration.secret("certificate")) == nil ? CWL("尚未导入") : CWL("已保存，启动时校验"))
                ]))
            }
            sections.append(SettingsSection([.note(self.httpsStatus), .note(self.portStatus)]))
            return sections
        }
        controller.onLeave = { [weak self] in self?.saveHTTPSFields() }
        return controller
    }

    private func updateDuckDNS() {
        guard !running, let address = browserAddress else { httpsStatus.text = CWL("请先停止 CarPlay，并连接 Wi-Fi。"); return }
        saveHTTPSFields()
        guard HTTPSConfiguration.normalizedDomain(httpsDomainField.text ?? "") != nil else { return }
        httpsStatus.text = CWL("正在更新解析…")
        Task { [weak self] in
            do { try await HTTPSConfiguration.updateDNS(address: address); self?.httpsStatus.text = CWL("解析已更新到 {1}，DNS 缓存生效可能需要稍等。", [String(describing: address)]) }
            catch { self?.httpsStatus.text = error.localizedDescription }
        }
    }

    private func chooseHTTPSCertificate() {
        guard !running else { return }
        saveHTTPSFields()
        guard HTTPSConfiguration.normalizedDomain(httpsDomainField.text ?? "") != nil else { httpsStatus.text = CWL("请先填写有效域名。"); return }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType(filenameExtension: "p12") ?? .data, UTType(filenameExtension: "pfx") ?? .data], asCopy: true)
        picker.delegate = self
        (settingsNavigation ?? self).present(picker, animated: true)
    }

    private func browserAddressRow(secure: Bool) -> SettingsRow {
        let address = { [unowned self] in secure ? self.secureBrowserURL : self.browserURL }
        var row = SettingsRow.action(secure ? CWL("复制 HTTPS 地址") : CWL("复制 HTTP 地址")) { [unowned self] in
            self.copySettingsAddress(address())
        }
        row.subtitle = { address() ?? CWL("地址暂不可用") }
        return row
    }

    private func copySettingsAddress(_ url: String?) {
        guard let url else {
            alert(CWL("无法复制地址"), browserPortError ?? CWL("请先连接 Wi-Fi。"))
            return
        }
        UIPasteboard.general.string = url
        alert(CWL("已复制"), url)
    }

    // MARK: 日志 / 实验 / 关于

    /// 导出诊断日志（日志页与关于页共用，避免用户来回找）。
    /// 导出诊断日志（日志页与关于页共用）。直接导出界面上的最新缓冲，
    /// 不再依赖 LocalDiagnosticLog 落盘（锁屏时写文件可能失败，导致导出内容不更新）。
    fileprivate func exportDiagnosticLog() {
        let header = CWL("CarWithin {1}（{2}）日志", ["v" + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-"),
                                                      Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "-"])
        let content = header + "\n" + lines.joined(separator: "\n")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("CarWithin-diagnostics.txt")
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            alert(CWL("导出失败"), error.localizedDescription)
            return
        }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        var presenter: UIViewController = self
        while let next = presenter.presentedViewController { presenter = next }
        presenter.present(sheet, animated: true)
    }

    /// 一键诊断：把设备信息、界面日志、最近一次协议抓包合成一个 txt。
    /// 用户只需要复现一次问题，点一下，发一个文件。
    /// 一键诊断正文：设备信息 + 界面事件日志 + 内嵌协议抓包。
    /// 上传时额外带上用户车型和问题现象。
    private func makeDiagnosticText(userModel: String, issue: String) -> (text: String, trace: String) {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "-"
        let device = Self.hardwareIdentifier()
        let model = recognizedZeehoModel ?? meterName ?? "-"
        let size = meterSizeText ?? "-"
        let traceURL = ProtocolTrace.shared.saveNow(CWL("一键导出诊断"))
        let traceText: String
        if let traceURL, let raw = try? String(contentsOf: traceURL, encoding: .utf8) {
            // 抓包特别大时只留末尾，避免打包/上传时内存暴涨。
            var safe = raw
            if safe.utf8.count > 6_000_000 {
                safe = CWL("（抓包过大，仅保留末尾部分）") + "\n" + String(safe.suffix(3_000_000))
            }
            traceText = Self.redactedDiagnosticText(safe)
        } else {
            traceText = CWL("（没有可用的协议抓包）")
        }
        var extra = ""
        if !userModel.isEmpty { extra += "用户车型：\(userModel)\n" }
        if !issue.isEmpty { extra += "问题现象：\(issue)\n" }
        let head = """
        ===== CarWithin 一键诊断 =====
        版本：\(version)（\(build)）
        系统：\(UIDevice.current.systemName) \(UIDevice.current.systemVersion) · \(device)
        输出：\(headUnitOutput.selectedTitle)
        仪表：\(model) · \(size)
        识别：\(recognizedZeehoModel ?? "-")
        本次启动：\(castAttemptSummary ?? "-")
        Wi-Fi：\(ssidField.text ?? "-")
        MFi：\(identity != nil ? CWL("已载入") : CWL("未载入"))
        唤醒密钥：\(ZeehoWakeStore.load() != nil ? CWL("已保存") : CWL("未保存"))
        \(extra)生成时间：\(ISO8601DateFormatter().string(from: Date()))
        说明：已自动隐藏 FTP 密码；HUID/HUName/IP 保留用于定位车型。

        """
        let content = head
            + "\n===== 诊断日志 =====\n" + Self.condensedLog(lines).joined(separator: "\n")
            + "\n\n===== 最近一次协议抓包 =====\n" + traceText
        // 整份文本都脱敏：界面日志里也可能带 FTP 账号、token。
        return (Self.redactedDiagnosticText(content), Self.redactedDiagnosticText(traceText))
    }

    /// 连续相同的日志合并为一条，避免刷屏和体积膨胀。
    private static func condensedLog(_ lines: [String]) -> [String] {
        var out: [String] = []
        var previous: String?
        var repeatCount = 0
        func flush() {
            guard let previous else { return }
            out.append(repeatCount > 1 ? "\(previous)（重复 \(repeatCount) 次）" : previous)
        }
        for line in lines {
            if line == previous {
                repeatCount += 1
            } else {
                flush()
                previous = line
                repeatCount = 1
            }
        }
        flush()
        return out
    }

    // MARK: - 一键提交 BUG 和建议（1.5.25）

    private func setupBugReportButton() {
        var config = UIButton.Configuration.filled()
        config.title = CWL("一键提交BUG和建议")
        config.image = UIImage(systemName: "ladybug.fill")
        config.imagePadding = 8
        config.cornerStyle = .capsule
        config.baseBackgroundColor = .systemRed
        config.baseForegroundColor = .white
        bugReportButton.configuration = config
        bugReportButton.translatesAutoresizingMaskIntoConstraints = false
        bugReportButton.isHidden = true
        bugReportButton.addTarget(self, action: #selector(presentBugReport), for: .touchUpInside)
        view.addSubview(bugReportButton)
        NSLayoutConstraint.activate([
            bugReportButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            bugReportButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            bugReportButton.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            bugReportButton.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
            bugReportButton.heightAnchor.constraint(equalToConstant: 48)
        ])
    }

    @objc private func presentBugReport() {
        let controller = BugReportViewController(selected: zeehoDisplayModel)
        controller.onSubmit = { [weak self] model, issue in
            self?.performDiagnosticUpload(model: model, issue: issue)
        }
        // 1.5.84：弹窗形式展示（不再包导航控制器）。
        (settingsNavigation ?? self).present(controller, animated: true)
    }

    // MARK: - 上传诊断日志（1.5.22）

    fileprivate func uploadDiagnosticLog() {
        let picker = ZeehoModelPickerController(selected: zeehoDisplayModel)
        picker.onPick = { [weak self] variant in
            guard let self else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.promptDiagnosticIssue(model: variant)
            }
        }
        let nav = UINavigationController(rootViewController: picker)
        (settingsNavigation ?? self).present(nav, animated: true)
    }

    private func promptDiagnosticIssue(model: String) {
        let alert = UIAlertController(
            title: CWL("上传诊断日志"),
            message: CWL("车型：") + ZeehoModelCatalog.display(model) + "\n" + CWL("可填写问题现象（选填）"),
            preferredStyle: .alert)
        alert.addTextField { $0.placeholder = CWL("例如：启动后仪表黑屏"); $0.clearButtonMode = .whileEditing }
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: CWL("上传"), style: .default) { [weak self, weak alert] _ in
            let issue = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            // 等 alert 完全收起再弹进度框，避免在正在 dismiss 的 alert 上 present。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                self?.performDiagnosticUpload(model: model, issue: issue)
            }
        })
        (settingsNavigation ?? self).present(alert, animated: true)
    }

    private func performDiagnosticUpload(model: String, issue: String, force: Bool = false) {
        if !force, lines.count < 15 {
            let alert = UIAlertController(title: CWL("日志内容很少"),
                                          message: CWL("当前事件日志只有 \(lines.count) 条，建议先复现问题再提交。仍要现在提交吗？"),
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
            alert.addAction(UIAlertAction(title: CWL("继续提交"), style: .default) { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    self?.performDiagnosticUpload(model: model, issue: issue, force: true)
                }
            })
            (settingsNavigation ?? self).present(alert, animated: true)
            return
        }
        let host: UIViewController = settingsNavigation ?? self
        // 1.5.85：不再 dismiss 当前弹窗（会关掉诊断面板），进度框挂到最上层。
        var top: UIViewController = host
        while let next = top.presentedViewController { top = next }
        let progress = UIAlertController(title: CWL("正在打包诊断…"), message: nil, preferredStyle: .alert)
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        spinner.translatesAutoresizingMaskIntoConstraints = false
        progress.view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: progress.view.centerXAnchor),
            spinner.bottomAnchor.constraint(equalTo: progress.view.bottomAnchor, constant: -22)
        ])
        top.present(progress, animated: true)

        // 诊断正文和 meta 都在主线程取，后台只做压缩和上传。
        let payload = makeDiagnosticText(userModel: ZeehoModelCatalog.display(model), issue: issue)
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "-"
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let time = stamp.string(from: Date())
        let safeModel = model.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "/", with: "-")
        let name = "CarWithin-\(version)-\(safeModel)-\(time).zip"
        let localIP = ReceiverConfiguration.wifiIPv4Address()
        let gateway = localIP.flatMap { instrumentTargetIP(local: $0) }
        let installId: String = {
            if let saved = UserDefaults.standard.string(forKey: "cwInstallId") { return saved }
            let value = UUID().uuidString
            UserDefaults.standard.set(value, forKey: "cwInstallId")
            return value
        }()
        let lastError = lines.last {
            ($0.contains("失败") || $0.contains("错误"))
                && !$0.contains("-50")
                && !$0.contains(CWL("后台保持开启失败"))
        } ?? ""
        let meta: [String: Any] = [
            "version": version,
            "build": build,
            "userModel": ZeehoModelCatalog.display(model),
            "issue": issue,
            "device": Self.hardwareIdentifier(),
            "output": headUnitOutput.selectedTitle,
            "ssid": ssidField.text ?? "",
            "ipv4": localIP ?? "",
            "gateway": gateway ?? "",
            "casting": running,
            "lastError": lastError,
            "logLines": lines.count,
            "installId": installId,
            "reportedSize": meterSizeText ?? "",
            "outputSize": zeehoSourcePreset?.description ?? "",
            "huName": meterName ?? "",
            "selectedModel": zeehoDisplayModel ?? "",
            "followReportedSize": (UserDefaults.standard.object(forKey: "zeehoFollowReportedSize") as? Bool ?? true),
            "generatedAt": ISO8601DateFormatter().string(from: Date())
        ]
        let metaData = (try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted])) ?? Data()
        let statsLines = diagnosticStatsLines
        diagnosticStatsLines.removeAll()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let summary = """
            CarWithin \(version)（\(build)）
            用户车型：\(ZeehoModelCatalog.display(model))
            问题：\(issue)
            仪表上报：\(self.meterSizeText ?? "-")
            输出尺寸：\(self.zeehoSourcePreset?.description ?? "-")
            最后错误：\(lastError)
            """
            let statsCSV: String
            if statsLines.isEmpty {
                statsCSV = "time,fps,bitrate_mbps,width,height\n" +
                    "\(ISO8601DateFormatter().string(from: Date())),\(String(format: "%.1f", currentZeehoFPS ?? 0))," +
                    "\(String(format: "%.2f", Double(currentZeehoBitrateBps ?? 0) / 1_000_000.0))," +
                    "\(zeehoSourcePreset?.width ?? 0),\(zeehoSourcePreset?.height ?? 0)\n"
            } else {
                statsCSV = "time,fps,bitrate_mbps,width,height\n" + statsLines.joined(separator: "\n") + "\n"
            }
            let zip = SimpleZip.archive(entries: [
                ("diagnostic.txt", Data(payload.text.utf8)),
                ("trace.txt", Data(payload.trace.utf8)),
                ("events.jsonl", StructuredEventLog.shared.snapshotData()),
                ("summary.txt", Data(summary.utf8)),
                ("stats.csv", Data(statsCSV.utf8)),
                ("meta.json", metaData)
            ])

            DispatchQueue.main.async {
                progress.title = CWL("正在上传…")
                DiagnosticUploader.shared.upload(zipName: name, zip: zip) { [weak self] result in
                    // URLSession 完成回调在 delegate 后台线程，UI 必须切回主线程。
                    DispatchQueue.main.async { [weak self] in
                        progress.dismiss(animated: true) {
                            guard let self else { return }
                            switch result {
                            case .success(let id):
                                self.alert(CWL("上传成功"), CWL("单号：") + id + "\n" + CWL("感谢反馈，日志已收到。"))
                            case .failure(let error):
                                DiagnosticUploader.shared.savePending(zipName: name, zip: zip)
                                self.alert(CWL("上传失败，已保存"),
                                           CWL("错误：") + error.localizedDescription + "\n"
                                           + CWL("日志已保存在本机，联网后打开 App 会自动重试。"))
                            }
                        }
                    }
                }
            }
        }
    }

    private static func redactedDiagnosticText(_ text: String) -> String {
        // 覆盖 FTP 账号、密码、token、key 等常见字段。
        let patterns: [(String, String)] = [
            ("\"pwd\"\\s*:\\s*\"[^\"]*\"", "\"pwd\":\"***\""),
            ("\"userName\"\\s*:\\s*\"[^\"]*\"", "\"userName\":\"***\""),
            ("\"username\"\\s*:\\s*\"[^\"]*\"", "\"username\":\"***\""),
            ("\"token\"\\s*:\\s*\"[^\"]*\"", "\"token\":\"***\""),
            ("\"key\"\\s*:\\s*\"[^\"]*\"", "\"key\":\"***\""),
            ("\"encryptValue\"\\s*:\\s*\"[^\"]*\"", "\"encryptValue\":\"***\"")
        ]
        var result = text
        for (pattern, replacement) in patterns {
            guard let expression = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(result.startIndex..., in: result)
            result = expression.stringByReplacingMatches(in: result, range: range, withTemplate: replacement)
        }
        return result
    }

    fileprivate func logPage() -> SettingsPageController {        let controller = page(CWL("日志")) { [unowned self] in
            [
                SettingsSection(footer: CWL("版本 {1}（{2}）· 最近 5000 条，不含 Wi-Fi 密码和 MFi 私钥。停止 CarPlay 时会自动存档到「文件」App → 我的 iPhone → CarWithin。", ["v" + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-"), Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "-"]), [.view(logView)]),
                SettingsSection([.action(CWL("复制日志"), icon: ("doc.on.doc.fill", .systemBlue)) { [unowned self] in
                    self.copyLog(); self.alert(CWL("已复制"), CWL("日志已复制到剪贴板。"))
                }, .action(CWL("导出诊断日志"), icon: ("square.and.arrow.up", .systemBlue)) { [unowned self] in
                    self.exportDiagnosticLog()
                }])
            ]
        }
        logView.constraints.filter { $0.firstAttribute == .height }.forEach { $0.constant = 380 }
        controller.onAppear = { [unowned self] in
            self.logView.text = self.lines.joined(separator: "\n")
            if !self.logView.text.isEmpty { self.logView.scrollRangeToVisible(NSRange(location: self.logView.text.utf16.count - 1, length: 1)) }
        }
        return controller
    }

    private func experimentSections() -> [SettingsSection] {
        var zeehoRows: [SettingsRow] = [
            .control(CWL("显式 ACK 媒体通知"), icon: ("checkmark.bubble.fill", .systemTeal), zeehoExpAckMediaSwitch),
            .control(CWL("开始投屏只发一次"), icon: ("arrow.up.circle.fill", .systemBlue), zeehoExpSingleStartSwitch),
            .control(CWL("AE8 用 1280×720"), icon: ("rectangle.on.rectangle", .systemIndigo), zeehoExpAE8CanvasSwitch),
            .control(CWL("AE8 备用通道（实验）"), icon: ("antenna.radiowaves.left.and.right", .systemOrange), ae8FallbackSwitch),
            .control(CWL("AE5i 避开上下系统栏（实验）"), icon: ("rectangle.inset.filled", .systemIndigo), zeehoAE5iCompactSwitch),
            .control(CWL("显示尺寸用手机屏（实验）"), icon: ("iphone", .systemTeal), zeehoExpPhoneScreenSwitch),
            .control(CWL("身份不带能力扩展（实验）"), icon: ("person.badge.key", .systemPurple), zeehoExpNoExSwitch)
        ]
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 16 {
            zeehoRows.insert(.control(CWL("本机对时改用开机计时（iOS 16 实验）"),
                                      icon: ("clock.arrow.circlepath", .systemBlue),
                                      localCarPlayIOS16UptimeSwitch), at: 4)
            zeehoRows.insert(.control(CWL("iOS 16 启动补关键画面（实验）"),
                                      icon: ("play.rectangle", .systemIndigo),
                                      localCarPlayIOS16OpeningSwitch), at: 5)
        }
        if running, outputMode.zeehoProfile != nil {
            zeehoRows.append(.action(CWL("试清理一次画面缓存（测试）"), icon: ("trash", .systemRed)) { [unowned self] in
                self.log(CWL("手动测试：清理极核画面缓存 · 程序物理内存 {1} MB",
                             [ProjectionMemory.footprintMiB().map(String.init) ?? "-"]))
                self.receiver.discardZeehoRenderCaches()
            })
        }
        let zeehoLabs = SettingsSection(CWL("极核实验"), footer: CWL("默认全部关闭；每次只开一个，测完上传日志，没改善就关掉。只影响极核投屏，不改其他车型。"), zeehoRows)
        return [zeehoLabs, SettingsSection(CWL("实验性功能"), footer: CWL("检查这台 iPhone 是否允许 App 发布本机 iAP2 配件端点（本机 CarPlay 的前提）。CarPlay 运行中不能测试。「诊断重连换车辆身份」只影响诊断：每次重连换一个车辆身份，验证 iPhone 是不是按旧身份缓存了 CarPlay 会话；默认关。"), [
            .action(CWL("测试本机传输能力"), icon: ("checkmark.shield.fill", .systemPink), detail: { [unowned self] in self.statusLabel.text }) { [unowned self] in
                self.testSameDeviceTransport()
            },
            .control(CWL("诊断重连换车辆身份（实验）"), icon: ("person.text.rectangle", .systemTeal), diagnosticFreshIdentitySwitch)
        ])]
    }

    private func presentRideMarker() {
        let alert = UIAlertController(title: CWL("骑行打点"),
                                      message: CWL("输入当前车速（km/h），用来对照未知协议帧。"),
                                      preferredStyle: .alert)
        alert.addTextField {
            $0.placeholder = CWL("例如 25")
            $0.keyboardType = .numberPad
        }
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: CWL("记录"), style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let speed = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            StructuredEventLog.shared.record("ride.marker",
                                             ["speed": speed,
                                              "model": self.zeehoDisplayModel ?? self.recognizedZeehoModel ?? "",
                                              "huName": self.meterName ?? ""])
            self.log(CWL("[RIDE] 骑行打点：{1} km/h · {2}",
                         [speed.isEmpty ? "-" : speed, self.meterName ?? "-"]))
        })
        (settingsNavigation ?? self).present(alert, animated: true)
    }

    /// 1.5.82：随时查看公告（首页使用说明行按钮）。
    private func presentAnnouncementPanel() {
        presentAnnouncementPanel(initial: AnnouncementService.cached())
    }

    /// 1.5.84：内置公告兜底 + 联网公告到达后替换（启动与首页按钮共用）。
    private func presentAnnouncementPanel(initial: AnnouncementItem?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.presentedViewController == nil else { return }
            let validInitial = initial.flatMap { $0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            let fallback = validInitial ?? AnnouncementItem.builtin
            let caption = "（" + CWL("当前 App 版本：") + self.installedAppVersion + "）"
            let panel = FloatingTextViewController(title: fallback.title, caption: caption,
                                                   text: fallback.body,
                                                   footer: CWL("公告会随版本更新，功能指引保持不变。"))
            self.present(panel, animated: true)
            Task { @MainActor [weak self, weak panel] in
                guard let self else { return }
                if let release = try? await CarWithinUpdateService.latest() {
                    let installed = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0
                    let caption = "（" + CWL("当前 App 版本：") + self.installedAppVersion
                        + (release.build > installed ? " · " + CWL("有更新 v") + release.version : " · " + CWL("最新版")) + "）"
                    panel?.updateCaption(caption)
                }
            }
            // 联网公告到达（含超时后返回）就替换内置/缓存内容。
            AnnouncementService.fetch { item in
                guard let item, item.enabled,
                      !item.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                DispatchQueue.main.async {
                    panel.updateContent(title: item.title, body: item.body)
                }
            }
        }
    }

    /// 1.5.88：注意事项（干净重连 7 步 + 提示）。1.6.4：按设计稿补上「仍不出画面」整段。
    private func presentNoticePanel() {
        let text = CWL("先做一次干净重连，按顺序，不要跳步：\n\n1  完全退出 CarWithin\n2  退出极核官方 App\n3  断开旁边其他手机与仪表的连接\n4  仪表关机再开机\n5  在仪表打开「投屏导航」\n6  手机连接仪表 Wi-Fi\n7  打开 CarWithin，只点一次「启动投屏」，不要连续点停止/启动\n\n仍不出画面\n\n· 回到 CarWithin 点「稳定性检测」，看问题出在网络还是 CarPlay；\n· 检测通过：再点「启动投屏」；\n· 检测失败：点「故障诊断」逐组尝试，或到「关于」导出诊断包。\n\n提示：不做第 1–2 步，仪表可能还占着旧会话，表现为能连上但一直没画面。")
        DispatchQueue.main.async { [weak self] in
            guard let self, self.presentedViewController == nil else { return }
            self.present(FloatingTextViewController(title: CWL("注意事项"), text: text,
                                                    footer: CWL("按顺序操作；任何一步失败都可以导出诊断包。"),
                                                    highlight: [CWL("仍不出画面")]), animated: true)
        }
    }

    private func presentLaunchAnnouncementIfNeeded() {
        guard !didOfferLaunchAnnouncement else { return }
        didOfferLaunchAnnouncement = true
        // 1.5.84：0.6 秒后直接弹（缓存/内置兜底），联网公告回来再替换，网络慢也不影响弹窗。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.presentAnnouncementPanel(initial: AnnouncementService.cached())
        }
    }

    private func diagnosticsSection() -> SettingsSection {
        var system = utsname(); uname(&system)
        let model = withUnsafeBytes(of: &system.machine) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        return SettingsSection(CWL("诊断信息"), [
            .page(CWL("日志"), icon: ("doc.text.fill", .systemGray)) { [unowned self] in self.logPage() },
            .action(CWL("最近一次协议抓包"), icon: ("doc.text.magnifyingglass", .systemTeal)) { [unowned self] in self.openLatestProtocolTrace() },
            // 1.6.6：改名「未识别仪表」——原「待确认仪表名」用户看不懂。
            .action(CWL("未识别仪表"), icon: ("questionmark.circle", .systemIndigo)) { [unowned self] in
                self.present(FloatingTextViewController(title: CWL("未识别仪表"),
                                                        caption: CWL("App 还没认出来的仪表，自动记在这"),
                                                        text: self.pendingZeehoHUNameText(),
                                                        footer: nil,
                                                        compact: true), animated: true)
            },
            .action(CWL("保存当前抓包"), icon: ("square.and.arrow.down", .systemBlue)) { [unowned self] in self.saveCurrentTrace() },
            .action(CWL("导出诊断日志"), icon: ("square.and.arrow.up", .systemBlue)) { [unowned self] in self.exportDiagnosticLog() },
            .action(CWL("骑行打点（对照协议）"), icon: ("flag.checkered", .systemOrange)) { [unowned self] in self.presentRideMarker() },
            .info(CWL("本机仪表上报"), meterSizeText ?? CWL("未获取")),
            .info(CWL("版本"), "v" + installedAppVersion + "（" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-") + "）"),
            .info(CWL("设备"), "\(model) · iOS \(UIDevice.current.systemVersion)"),
            .info(CWL("MFi 身份"), identity != nil ? CWL("已载入") : CWL("未载入"))
        ])
    }

    private func diagnosticsPage() -> SettingsPageController {
        page(CWL("手动诊断")) { [unowned self] in
            [diagnosticsSection()]
        }
    }

    /// 1.5.77：实验区——集中极核实验开关、遥测、车把音量键。
    private func experimentPage() -> SettingsPageController {
        page(CWL("实验区")) { [unowned self] in
            experimentSections() + [
                SettingsSection(CWL("其他实验"), footer: CWL("均为实验功能，默认关闭；测完上传日志。"), [
                    .page(CWL("极核遥测（实验）"), icon: ("waveform.path.ecg", .systemTeal)) { [unowned self] in self.zeehoTelemetryPage() },
                    .page(CWL("车把音量键（实验）"), icon: ("speaker.wave.2.circle.fill", .systemIndigo), detail: {
                        UserDefaults.standard.bool(forKey: "handlebarVolumeEnabled") ? CWL("开启") : CWL("关闭")
                    }) { HandlebarVolumeSettingsController() }
                ])
            ]
        }
    }

    fileprivate func aboutPage() -> SettingsPageController {
        page(CWL("关于")) { [unowned self] in
            [
                SettingsSection(footer: CWL("极核专版：只保留浏览器 / CarLife / AirPlay / 极核四类输出。新增极核自适应、原生手机号登录、BLE 唤醒、把件按键、蓝牙绑定与自启动门禁、开场动画优化、PXC 完整握手；其他品牌车型入口已从界面移除。"), [
                    .view(self.aboutIdentityCard())
                ]),
                SettingsSection(footer: "Copyright © 2026 xmz28", self.aboutLinks() + [.info(CWL("极核适配"), CWL("飞扬大大 · 大肥鱼（AI 助手）"))])
            ]
        }
    }

    /// 本分支改版记录（问题 → 修改）。




    /// 手动保存当前会话抓包（成功会话也能存，便于和失败记录对比）。
    fileprivate func saveCurrentTrace() {
        if let url = ProtocolTrace.shared.saveNow(CWL("手动保存")) {
            log(CWL("已保存当前抓包：") + url.lastPathComponent)
            openLatestProtocolTrace()
        } else {
            alert(CWL("暂无抓包"), CWL("还没有记录到协议收发，先启动一次投屏再试。"))
        }
    }

    /// 打开最近一次自动保存的协议抓包。
    fileprivate func openLatestProtocolTrace() {
        let manager = FileManager.default
        guard let documents = manager.urls(for: .documentDirectory, in: .userDomainMask).first,
              let files = try? manager.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil) else {
            alert(CWL("没有抓包"), CWL("还没有生成过协议抓包：连接失败或协商后 20 秒无首帧时会自动保存。"))
            return
        }
        let traces = files
            .filter { $0.lastPathComponent.hasPrefix("protocol-fail-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        guard let latest = traces.first else {
            alert(CWL("没有抓包"), CWL("还没有生成过协议抓包：连接失败或协商后 20 秒无首帧时会自动保存。"))
            return
        }
        let sheet = UIActivityViewController(activityItems: [latest], applicationActivities: nil)
        let presenter = settingsNavigation?.topViewController ?? self
        sheet.popoverPresentationController?.sourceView = presenter.view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
        presenter.present(sheet, animated: true)
    }

    /// 1.6.12：只做手动 Bonjour 扫描；点选后才写入固定地址并关闭自动查找。
    private func scanZeehoDashes() {
        guard !running, !waitingForNetwork, !testingCasting, !diagnosticComboRunning else { return }
        guard let local = ReceiverConfiguration.wifiIPv4Address() else {
            alert(CWL("未连接 Wi-Fi"), CWL("请先连接仪表 Wi-Fi。"))
            return
        }
        guard let presenter = settingsNavigation?.topViewController else { return }
        let mode = outputMode
        updateZeehoStatus(CWL("正在通过 Bonjour 扫描极核仪表…"))
        reloadVisibleSettings()
        ZeehoDiscovery.shared.start(timeout: 4) { [weak self, weak presenter] results in
            guard let self, let presenter,
                  self.settingsNavigation?.topViewController === presenter,
                  presenter.presentedViewController == nil,
                  presenter.viewIfLoaded?.window != nil,
                  !self.running, !self.waitingForNetwork, !self.testingCasting, !self.diagnosticComboRunning,
                  self.outputMode == mode else { return }
            guard ReceiverConfiguration.wifiIPv4Address() == local else {
                self.updateZeehoStatus(CWL("网络已变化，请重新扫描。"))
                self.reloadVisibleSettings()
                return
            }
            let dashes = TailingDiscovery.localDashes(results, localIP: local, port: TailingPorts.ios.announcement)
                .sorted { $0.host == $1.host ? $0.port < $1.port : $0.host < $1.host }
            self.updateZeehoStatus(dashes.isEmpty
                ? CWL("未发现极核仪表，请确认已连接仪表 Wi-Fi。")
                : CWL("扫描完成，发现 {1} 台极核仪表。", [String(dashes.count)]))
            self.reloadVisibleSettings()
            guard !dashes.isEmpty else { return }
            let sheet = UIAlertController(title: CWL("选择极核仪表"),
                                          message: CWL("选择后将使用固定地址，并关闭自动查找。"),
                                          preferredStyle: .actionSheet)
            for dash in dashes {
                sheet.addAction(UIAlertAction(title: dash.serviceName + "\n" + dash.summary,
                                              style: .default) { [weak self] _ in
                    guard let self, !self.running, !self.waitingForNetwork, !self.testingCasting,
                          !self.diagnosticComboRunning, self.outputMode == mode,
                          ReceiverConfiguration.wifiIPv4Address() == local else { return }
                    self.activeZeehoAddressField.text = dash.host
                    self.saveHeadUnitOutput()
                    let toggle = mode == .zeehoSEPlus
                        ? self.zeehoSEPlusAutomaticSwitch : self.zeeho62AutomaticSwitch
                    toggle.setOn(false, animated: true)
                    self.updateZeehoStatus(CWL("已选择极核仪表 ") + dash.host)
                    self.zeehoAutomaticAddressChanged()
                })
            }
            sheet.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
            if let popover = sheet.popoverPresentationController {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY,
                                            width: 0, height: 0)
                popover.permittedArrowDirections = []
            }
            presenter.present(sheet, animated: true)
        }
    }

    private func aboutIdentityCard() -> UIView {
        let info = Bundle.main.infoDictionary ?? [:]
        let primaryIcon = (info["CFBundleIcons"] as? [String: Any])?["CFBundlePrimaryIcon"] as? [String: Any]
        let iconName = (primaryIcon?["CFBundleIconFiles"] as? [String])?.first
        let image = iconName.flatMap { UIImage(named: $0) } ?? Self.carButtonIcon.flatMap { UIImage(data: $0) }
        let icon = UIImageView(image: image)
        icon.contentMode = .scaleAspectFit
        icon.layer.cornerRadius = 17
        icon.layer.cornerCurve = .continuous
        icon.clipsToBounds = true
        icon.isAccessibilityElement = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 76),
            icon.heightAnchor.constraint(equalTo: icon.widthAnchor)
        ])
        let name = UILabel()
        name.text = "CarWithin"
        name.font = .preferredFont(forTextStyle: .title2)
        name.adjustsFontForContentSizeCategory = true
        name.accessibilityTraits.insert(.header)
        let version = UILabel()
        version.text = CWL("版本 {1}（{2}）· 天涯过客", ["v" + String(describing: info["CFBundleShortVersionString"] as? String ?? "-"), String(describing: info["CFBundleVersion"] as? String ?? "-")])
        version.font = .preferredFont(forTextStyle: .subheadline)
        version.textColor = .secondaryLabel
        version.textAlignment = .center
        version.numberOfLines = 0
        version.adjustsFontForContentSizeCategory = true
        let based = UILabel()
        based.text = CWL("基于作者 V1.0.10 修改优化")
        based.font = .preferredFont(forTextStyle: .caption1)
        based.textColor = .tertiaryLabel
        based.textAlignment = .center
        based.numberOfLines = 0
        based.adjustsFontForContentSizeCategory = true
        let introduction = UILabel()
        introduction.text = CWL("在 iPhone 上启动 CarPlay，通过浏览器或兼容的 CarLife 车机查看和操控。")
        introduction.font = .preferredFont(forTextStyle: .subheadline)
        introduction.textColor = .secondaryLabel
        introduction.adjustsFontForContentSizeCategory = true
        introduction.textAlignment = .center
        introduction.numberOfLines = 0

        let card = UIStackView(arrangedSubviews: [icon, name, version, based, introduction])
        card.axis = .vertical
        card.alignment = .center
        card.spacing = 4
        card.setCustomSpacing(12, after: icon)
        card.setCustomSpacing(12, after: based)
        card.setCustomSpacing(12, after: version)
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 16, leading: 8, bottom: 16, trailing: 8)
        return card
    }

}
extension ReceiverViewController: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first, !running else { return }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 512 * 1024,
              let data = try? Data(contentsOf: url) else { alert(CWL("无法导入"), CWL("请选择不超过 512 KB 的 P12 证书。")); return }
        let prompt = UIAlertController(title: CWL("证书密码"), message: CWL("密码与证书仅保存在本机 Keychain。"), preferredStyle: .alert)
        prompt.addTextField { $0.isSecureTextEntry = true; $0.placeholder = CWL("P12 密码，可为空") }
        prompt.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        prompt.addAction(UIAlertAction(title: CWL("导入"), style: .default) { [weak self, weak prompt] _ in
            do {
                try HTTPSConfiguration.importCertificate(data, password: prompt?.textFields?.first?.text ?? "")
                self?.httpsStatus.text = CWL("证书通过本机域名、有效期和信任校验，重新启动 CarPlay 后生效。")
                self?.reloadVisibleSettings()
            } catch { self?.httpsStatus.text = error.localizedDescription }
        })
        let presentPrompt = { [weak self] in
            guard let self else { return }
            (self.settingsNavigation ?? self).present(prompt, animated: true)
        }
        if controller.presentingViewController != nil {
            controller.dismiss(animated: true, completion: presentPrompt)
        } else {
            DispatchQueue.main.async(execute: presentPrompt)
        }
    }
}

extension ReceiverViewController: UIAdaptivePresentationControllerDelegate {
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        if presentationController.presentedViewController === updateSheet {
            if updateSheetAutomatic { AppUpdatePolicy().snooze() }
            updateSheetAutomatic = false
        } else {
            settingsDismissed()
        }
    }
}

extension ReceiverViewController: PHPickerViewControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        guard let provider = results.first?.itemProvider else {
            picker.dismiss(animated: true)
            return
        }
        let identifier = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true }
            ?? UTType.image.identifier
        picker.dismiss(animated: true) { [weak self] in
            self?.importVehicleIcon(from: provider, typeIdentifier: identifier)
        }
    }

    private func importVehicleIcon(from provider: NSItemProvider, typeIdentifier: String) {
        importingVehicleIcon = true
        reloadVisibleSettings()
        provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { [weak self] url, _ in
            let png = url.flatMap(Self.vehicleIconPNG(at:))
            DispatchQueue.main.async {
                guard let self else { return }
                self.importingVehicleIcon = false
                defer { self.reloadVisibleSettings() }
                guard let png else {
                    self.alert(CWL("无法读取图片"), CWL("请选择另一张照片再试。"))
                    return
                }
                UserDefaults.standard.set(png, forKey: Self.customVehicleIconKey)
            }
        }
    }
}

// MARK: - 测试投屏（先识别锁定，再稳定性轮测）

/// 一次连接尝试。
struct ZeehoTestAttempt {
    var connected = false
    var sizeText: String?
    var firstFrameSeconds: Double?
    var fps: Double?
    var failure: String?
    var mismatch = false
    var isSuccess: Bool { firstFrameSeconds != nil && failure == nil && !mismatch }

    var shortLine: String {
        if isSuccess {
            let size = sizeText ?? "-"
            let fpsText = fps.map { String(format: "%.1f FPS", $0) } ?? CWL("帧率未知")
            return CWL("✅ {1} · 首帧 {2}s · {3}", [
                size, String(format: "%.1f", firstFrameSeconds ?? 0), fpsText
            ])
        }
        if mismatch { return CWL("❌ 尺寸与锁定值不符") }
        if firstFrameSeconds != nil { return CWL("⚠️ 出画后断开") }
        if connected { return CWL("⚠️ 能连但无首帧") }
        if let failure {
            let friendly = InstrumentErrorText.friendly(failure)
            let text = friendly.count > 50 ? String(friendly.prefix(50)) + "…" : friendly
            return CWL("❌ {1}", [text])
        }
        return CWL("❌ 连接失败")
    }
}

/// 一个协议组合的 3 次尝试。
struct ZeehoComboTestResult {
    let combo: ZeehoAdaptiveCombo
    var attempts: [ZeehoTestAttempt] = []

    var successCount: Int { attempts.filter { $0.isSuccess }.count }

    var averageFPS: Double? {
        let values = attempts.filter { $0.isSuccess }.compactMap { $0.fps }
        guard !values.isEmpty else { return nil }
        return values.reduce(0.0, +) / Double(values.count)
    }

    /// 成功轮次里的最差帧率；推荐帧率按它算，避免一次 60、两次 22 被平均成 34。
    var minimumFPS: Double? {
        attempts.filter { $0.isSuccess }.compactMap { $0.fps }.min()
    }

    var averageFirstFrame: Double? {
        let values = attempts.filter { $0.isSuccess }.compactMap { $0.firstFrameSeconds }
        guard !values.isEmpty else { return nil }
        return values.reduce(0.0, +) / Double(values.count)
    }

    var lastFailure: String? {
        for attempt in attempts.reversed()
        where attempt.failure != nil && !attempt.isSuccess && !attempt.mismatch {
            return attempt.failure
        }
        return nil
    }

    var summaryLine: String {
        let rate = "\(successCount)/\(attempts.count)"
        if successCount > 0 {
            let size = attempts.first(where: { $0.sizeText != nil })?.sizeText ?? "-"
            let first = averageFirstFrame.map { String(format: "%.1fs", $0) } ?? "-"
            let fps = averageFPS.map { String(format: "%.1f FPS", $0) } ?? CWL("帧率未知")
            var line = CWL("{1} · {2} · 首帧 {3} · {4}", [rate, size, first, fps])
            if successCount < attempts.count {
                line += CWL(" · {1} 次失败", [String(attempts.count - successCount)])
            }
            return line
        }
        if attempts.contains(where: { $0.mismatch }) {
            return CWL("{1} · 仪表上报尺寸与锁定值不符", [rate])
        }
        if attempts.contains(where: { $0.firstFrameSeconds != nil && !$0.isSuccess }) {
            return CWL("{1} · 出画后断开", [rate])
        }
        if attempts.contains(where: { $0.connected }) {
            return CWL("{1} · 能连但无首帧", [rate])
        }
        if let failure = lastFailure {
            let friendly = InstrumentErrorText.friendly(failure)
            let text = friendly.count > 50 ? String(friendly.prefix(50)) + "…" : friendly
            return CWL("{1} · {2}", [rate, text])
        }
        return CWL("{1} · 未建立连接", [rate])
    }
}

/// 测试给出的推荐设置。
struct ZeehoTestRecommendation {
    let combo: ZeehoAdaptiveCombo
    let size: InstrumentFrameSize
    let model: String?
    let huName: String?
    let successCount: Int
    let attemptCount: Int
    let averageFPS: Double?
    let minimumFPS: Double?
    let isNative: Bool
    let downgrade: Bool
    let frameRate: ZeehoFrameRate?
    let bitrate: ZeehoBitrate?
    let encodeProfile: ZeehoEncodeProfile?
}

// MARK: - 唤醒设置（OpenCfMoto 协议）

struct ZeehoWakeMaterial {
    let token: Data
    let key: Data
    let hmiAddress: String?
}

enum ZeehoWakeStore {
    private static let service = "com.hanlinzhou.SameDeviceCarPlayPoC.zeeho"
    private static let account = "bleWake"

    static func save(token: Data, key: Data, hmiAddress: String?) {
        var payload: [String: Any] = [
            "token": token.base64EncodedString(),
            "key": key.base64EncodedString()
        ]
        if let hmiAddress { payload["hmi"] = hmiAddress }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func load() -> ZeehoWakeMaterial? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let json = try? JSONSerialization.jsonObject(with: data),
              let object = json as? [String: Any],
              let tokenText = object["token"] as? String,
              let token = Data(base64Encoded: tokenText), token.count == 64,
              let keyText = object["key"] as? String,
              let key = Data(base64Encoded: keyText), key.count == 32 else { return nil }
        return ZeehoWakeMaterial(token: token, key: key, hmiAddress: object["hmi"] as? String)
    }

    static func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// 复刻 OpenCfMoto 的 CFMOTO MotoPlay BLE 唤醒：
/// 扫描 → 订阅 NOTIFY → 0x5A(encryptValue) → 0x5B 挑战 → AES-256-ECB → 0x5C → 0x5D ACK。
final class ZeehoBleWake: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let serviceUUID = CBUUID(string: "0000B354-D6D8-C7EC-BDF0-EAB1BFC6BCBC")
    static let writeUUID = CBUUID(string: "0000B356-D6D8-C7EC-BDF0-EAB1BFC6BCBC")
    static let notifyUUID = CBUUID(string: "0000B357-D6D8-C7EC-BDF0-EAB1BFC6BCBC")

    private let token: Data
    private let key: Data
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var notifyChar: CBCharacteristic?
    private var buffer = Data()
    private var started = false
    private var finished = false
    private var ready = false
    private var timeout: DispatchWorkItem?
    private var phaseTimer: DispatchWorkItem?
    private var scanPhase = -1
    private var began = false
    private var boundIdentifier: UUID?
    private var boundName: String?

    var onLog: ((String) -> Void)?
    var onReady: (() -> Void)?
    var onFailure: ((String) -> Void)?

    init(token: Data, key: Data) {
        self.token = token
        self.key = key
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func start() {
        guard !started, !finished else { return }
        started = true
        let item = DispatchWorkItem { [weak self] in
            self?.fail(self?.boundIdentifier == nil
                       ? "没有找到支持 BLE 唤醒的仪表（该车型可能不支持）"
                       : "验证绑定超时：没有连上绑定的蓝牙")
        }
        timeout = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: item)
        if central.state == .poweredOn { begin() }
    }

    /// 直接连已绑定的蓝牙做验证，不扫描（用于「验证绑定」）。
    func startBound(identifier: UUID, name: String?) {
        boundIdentifier = identifier
        boundName = name
        scanPhase = -2
        start()
    }

    private func begin() {
        guard !began, !finished else { return }
        began = true
        if let id = boundIdentifier { connectBound(id) } else { startPhase(0) }
    }

    private func connectBound(_ id: UUID) {
        let list = central.retrievePeripherals(withIdentifiers: [id])
        guard let p = list.first else {
            fail("绑定的蓝牙不在系统里，请重新绑定")
            return
        }
        peripheral = p
        p.delegate = self
        onLog?("验证绑定：连接 \(boundName ?? p.name ?? "设备")…")
        central.connect(p, options: nil)
    }

    func stop() {
        finished = true
        timeout?.cancel(); timeout = nil
        phaseTimer?.cancel(); phaseTimer = nil
        central?.stopScan()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        writeChar = nil
        notifyChar = nil
    }

    /// 两段式：先按 B354 服务过滤；扫不到再按名字扫，且只允许连一次。
    private func startPhase(_ phase: Int) {
        guard !finished, central.state == .poweredOn else { return }
        scanPhase = phase
        central.stopScan()
        phaseTimer?.cancel()
        if phase == 0 {
            onLog?("扫描支持唤醒的仪表 BLE（B354）…")
            central.scanForPeripherals(withServices: [Self.serviceUUID],
                                       options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        } else {
            onLog?("没有扫到 B354，按名称再试一次（只连一次）…")
            central.scanForPeripherals(withServices: nil,
                                       options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        }
        let next = DispatchWorkItem { [weak self] in
            guard let self, !self.finished, self.peripheral == nil else { return }
            if phase == 0 {
                self.startPhase(1)
            } else {
                self.fail("没有找到支持 BLE 唤醒的仪表（该车型可能不支持）")
            }
        }
        phaseTimer = next
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: next)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if started { begin() }
        case .poweredOff:
            fail("蓝牙未打开")
        case .unauthorized:
            fail("蓝牙权限被拒绝")
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard self.peripheral == nil else { return }
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        if scanPhase == 1 {
            let upper = name.uppercased()
            guard ["CFDL", "CFMOTO", "ZEEHO", "GUV"].contains(where: { upper.contains($0) }) else { return }
        }
        central.stopScan()
        phaseTimer?.cancel(); phaseTimer = nil
        self.peripheral = peripheral
        peripheral.delegate = self
        onLog?("找到 \(name.isEmpty ? "未命名设备" : name)，连接中…")
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        onLog?("已连接，发现服务…")
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        fail("连接失败：\(error?.localizedDescription ?? "未知")")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if ready {
            onLog?("BLE 已断开；唤醒可能失效，请重新唤醒")
        } else if !finished {
            fail("连接中途断开")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error { fail("发现服务失败：\(error.localizedDescription)"); return }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            fail("该车型不支持 BLE 唤醒（没有 B354 服务）"); return
        }
        peripheral.discoverCharacteristics([Self.writeUUID, Self.notifyUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error { fail("发现特征失败：\(error.localizedDescription)"); return }
        for characteristic in service.characteristics ?? [] {
            if characteristic.uuid == Self.writeUUID { writeChar = characteristic }
            if characteristic.uuid == Self.notifyUUID { notifyChar = characteristic }
        }
        guard writeChar != nil, let notifyChar else { fail("缺少 B356/B357 特征"); return }
        onLog?("写/通知特征就绪，单次写入上限 \(peripheral.maximumWriteValueLength(for: .withResponse)) 字节")
        peripheral.setNotifyValue(true, for: notifyChar)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error { fail("订阅通知失败：\(error.localizedDescription)"); return }
        guard characteristic.uuid == Self.notifyUUID, characteristic.isNotifying else { return }
        onLog?("通知已开启，发送 0x5A 认证包…")
        sendAuth()
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error { fail("写入失败：\(error.localizedDescription)") }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error { fail("读取通知失败：\(error.localizedDescription)"); return }
        guard let value = characteristic.value else { return }
        onLog?("BLE 通知 \(value.count) 字节：" + value.map { String(format: "%02x", $0) }.joined())
        buffer.append(value)
        processFrames()
    }

    private func sendAuth() {
        guard let peripheral, let writeChar else { fail("BLE 特征未就绪"); return }
        let frame = Self.frame(cmd: 0x5A, payload: token)
        onLog?("发送 0x5A（\(frame.count) 字节）")
        peripheral.writeValue(frame, for: writeChar, type: .withResponse)
    }

    private func processFrames() {
        // 注意：Data 切片的 index 继承父 buffer，不能假设从 0 开始；
        // 统一转成 [UInt8] + 显式 offset，避免 removeFirst 之后越界闪退。
        let bytes = [UInt8](buffer)
        var offset = 0
        while bytes.count - offset >= 7 {
            guard bytes[offset] == 0xAB, bytes[offset + 1] == 0xCD else {
                buffer.removeAll(); return
            }
            let length = Int(bytes[offset + 3]) | (Int(bytes[offset + 4]) << 8)
            let total = 7 + length
            guard bytes.count - offset >= total else { break }
            let cmd = bytes[offset + 2]
            let payload = Data(bytes[(offset + 5)..<(offset + 5 + length)])
            var sum = Int(cmd) + Int(bytes[offset + 3]) + Int(bytes[offset + 4])
            for byte in payload { sum += Int(byte) }
            let crc = UInt8(sum & 0xff)
            guard bytes[offset + 5 + length] == crc, bytes[offset + 6 + length] == 0xCF else {
                offset += total
                continue
            }
            offset += total
            handle(cmd: cmd, payload: payload)
            if finished { buffer.removeAll(); return }
        }
        if offset > 0 { buffer = Data(bytes[offset...]) }
    }

    private func handle(cmd: UInt8, payload: Data) {
        switch cmd {
        case 0x5B:
            guard let raw = Self.unwrap(payload),
                  let text = String(data: raw, encoding: .ascii),
                  let cipher = Self.hexData(text), cipher.count == 16 else {
                fail("0x5B 挑战格式不对"); return
            }
            guard let plain = Self.aesDecrypt(cipher, key: key) else {
                fail("0x5B AES 解密失败"); return
            }
            onLog?("0x5B 挑战解出 \(plain.count) 字节")
            guard let peripheral, let writeChar else { fail("BLE 特征未就绪"); return }
            let frame = Self.frame(cmd: 0x5C, payload: plain)
            peripheral.writeValue(frame, for: writeChar, type: .withResponse)
        case 0x5D:
            ready = true
            finished = true
            timeout?.cancel(); timeout = nil
            onLog?("0x5D ACK：仪表 PXC/10930 已解锁")
            onReady?()
        default:
            onLog?("忽略命令 0x\(String(cmd, radix: 16))")
        }
    }

    private func fail(_ reason: String) {
        guard !finished else { return }
        finished = true
        timeout?.cancel(); timeout = nil
        central?.stopScan()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        onLog?("失败：\(reason)")
        onFailure?(reason)
    }

    static func frame(cmd: UInt8, payload: Data) -> Data {
        var proto = Data([0x0A])
        proto.append(varint(payload.count))
        proto.append(payload)
        var out = Data([0xAB, 0xCD, cmd,
                        UInt8(proto.count & 0xff), UInt8((proto.count >> 8) & 0xff)])
        out.append(proto)
        var sum = Int(cmd) + Int(proto.count & 0xff) + Int((proto.count >> 8) & 0xff)
        for byte in proto { sum += Int(byte) }
        out.append(UInt8(sum & 0xff))
        out.append(0xCF)
        return out
    }

    static func varint(_ value: Int) -> Data {
        var value = value
        var out = Data()
        repeat {
            var byte = UInt8(value & 0x7f)
            value >>= 7
            if value != 0 { byte |= 0x80 }
            out.append(byte)
        } while value != 0
        return out
    }

    static func unwrap(_ proto: Data) -> Data? {
        guard proto.count >= 2, proto[0] == 0x0A else { return nil }
        var index = 1
        var length = 0
        var shift = 0
        while index < proto.count {
            let byte = Int(proto[index])
            index += 1
            length |= (byte & 0x7f) << shift
            if byte & 0x80 == 0 { break }
            shift += 7
            if shift > 28 { return nil }
        }
        guard index + length <= proto.count else { return nil }
        return proto.subdata(in: index..<(index + length))
    }

    static func hexData(_ hex: String) -> Data? {
        let clean = hex.replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count % 2 == 0 else { return nil }
        var out = Data(capacity: clean.count / 2)
        var index = clean.startIndex
        while index < clean.endIndex {
            let next = clean.index(index, offsetBy: 2)
            guard let byte = UInt8(clean[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }

    static func aesDecrypt(_ cipher: Data, key: Data) -> Data? {
        let capacity = cipher.count + kCCBlockSizeAES128
        var out = Data(count: capacity)
        var outLength = 0
        let cipherCount = cipher.count
        let keyCount = key.count
        let status = out.withUnsafeMutableBytes { outBytes in
            cipher.withUnsafeBytes { cipherBytes in
                key.withUnsafeBytes { keyBytes in
                    CCCrypt(CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                            keyBytes.baseAddress, keyCount, nil,
                            cipherBytes.baseAddress, cipherCount,
                            outBytes.baseAddress, capacity, &outLength)
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return Data(out.prefix(outLength))
    }
}

/// 极核网页登录：直接加载官方 dashboard，hook fetch/XHR 抓 encryptValue/key/hmiAddress。
final class ZeehoWakeLoginController: UIViewController, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    var onFinished: (() -> Void)?
    private var webView: WKWebView!
    private let statusLabel = UILabel()
    private var didSave = false

    override func viewDidLoad() {
        super.viewDidLoad()
        title = CWL("极核账号登录")
        view.backgroundColor = .systemBackground
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: CWL("关闭"), style: .plain,
                                                            target: self, action: #selector(closePanel))
        navigationItem.rightBarButtonItems = [
            UIBarButtonItem(title: CWL("Safari"), style: .plain, target: self, action: #selector(openInSafari)),
            UIBarButtonItem(title: CWL("粘贴 ZH1"), style: .plain, target: self, action: #selector(pasteZH1))
        ]

        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "zeeho")
        let hook = """
        (function(){
          const send = text => {
            if (typeof text !== 'string' || text.length > 2000000) return;
            if (text.indexOf('encryptValue') < 0) return;
            try { window.webkit.messageHandlers.zeeho.postMessage({ raw: text }); } catch (e) {}
          };
          const originalFetch = window.fetch;
          window.fetch = async function() {
            const response = await originalFetch.apply(this, arguments);
            try { response.clone().text().then(send); } catch (e) {}
            return response;
          };
          const originalOpen = XMLHttpRequest.prototype.open;
          const originalSend = XMLHttpRequest.prototype.send;
          XMLHttpRequest.prototype.open = function() {
            this.__cwTracked = true;
            return originalOpen.apply(this, arguments);
          };
          XMLHttpRequest.prototype.send = function() {
            if (this.__cwTracked) {
              this.addEventListener('load', () => { try { send(this.responseText); } catch (e) {} });
            }
            return originalSend.apply(this, arguments);
          };
        })();
        """
        config.userContentController.addUserScript(WKUserScript(source: hook, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let decoder = #"""
        (function(){
          const b64url = s => { s = s.replace(/-/g, '+').replace(/_/g, '/'); while (s.length % 4) s += '='; return s; };
          const fromB64 = s => Uint8Array.from(atob(b64url(s)), c => c.charCodeAt(0));
          const readText = (p, i) => { const n = p[i++]; const s = new TextDecoder().decode(p.slice(i, i + n)); return [s, i + n]; };
          const readVarint = (p, i) => { let v = 0, shift = 0, b; do { b = p[i++]; v |= (b & 127) << shift; shift += 7; } while (b & 128); return [v, i]; };
          async function decode(code) {
            if (typeof code !== 'string' || !code.startsWith('ZH1:')) throw new Error('不是 ZH1 码');
            const raw = fromB64(code.slice(4));
            const flags = raw[0];
            let payload = raw.slice(1, raw.length - 4);
            if (flags & 1) {
              if (typeof DecompressionStream === 'undefined') throw new Error('当前系统不支持解压');
              const stream = new Blob([payload]).stream().pipeThrough(new DecompressionStream('deflate-raw'));
              payload = new Uint8Array(await new Response(stream).arrayBuffer());
            }
            let i = 0; i++;
            let version; [version, i] = readVarint(payload, i);
            let model; [model, i] = readText(payload, i);
            const bt = payload.slice(i, i + 6); i += 6;
            const hmi = payload.slice(i, i + 6); i += 6;
            const token = payload.slice(i, i + 64); i += 64;
            const key = payload.slice(i, i + 32); i += 32;
            const iv = payload.slice(i, i + 16); i += 16;
            const b64 = arr => btoa(String.fromCharCode.apply(null, arr));
            return { token: b64(token), key: b64(key),
                     hmiAddress: Array.from(hmi).map(x => x.toString(16).padStart(2, '0')).join(':') };
          }
          window.__cwDecodeZH1 = decode;
        })();
        """#
        config.userContentController.addUserScript(WKUserScript(source: decoder, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.5 Mobile/15E148 Safari/604.1"
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0
        statusLabel.text = CWL("登录后选择车辆 → 复制信息；页面卡住时点右上角 Safari 登录，再回来粘贴 ZH1。密钥只保存在本机。")
        view.addSubview(statusLabel)

        NSLayoutConstraint.activate([
            statusLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            webView.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 8),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        if let url = URL(string: "https://lswlc33.github.io/zeeho-3d-models/vehicle-info.html") {
            webView.load(URLRequest(url: url))
        }
    }

    deinit {
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "zeeho")
    }

    @objc private func closePanel() { dismiss(animated: true) }

    @objc private func openInSafari() {
        guard let url = URL(string: "https://lswlc33.github.io/zeeho-3d-models/vehicle-info.html") else { return }
        UIApplication.shared.open(url)
    }

    @objc private func pasteZH1() {
        let alert = UIAlertController(title: CWL("粘贴 ZH1 码"),
                                      message: CWL("在 Safari 登录后选择车辆、复制信息，把以 ZH1: 开头的整段粘贴到这里。"),
                                      preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "ZH1:..."
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: CWL("导入"), style: .default) { [weak self, weak alert] _ in
            let code = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            self?.decodePasted(code)
        })
        present(alert, animated: true)
    }

    private func decodePasted(_ code: String) {
        guard code.hasPrefix("ZH1:") else {
            statusLabel.text = CWL("粘贴内容不是 ZH1 码。")
            return
        }
        guard let data = try? JSONEncoder().encode(code),
              let literal = String(data: data, encoding: .utf8) else { return }
        let js = "window.__cwDecodeZH1(\(literal)).then(m => window.webkit.messageHandlers.zeeho.postMessage({material:m})).catch(e => window.webkit.messageHandlers.zeeho.postMessage({error:String(e)}))"
        webView.evaluateJavaScript(js) { [weak self] _, error in
            if let error {
                self?.statusLabel.text = CWL("页面还没准备好：") + error.localizedDescription
            } else {
                self?.statusLabel.text = CWL("正在解析 ZH1…")
            }
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url { webView.load(URLRequest(url: url)) }
        return nil
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "zeeho", !didSave else { return }
        if let body = message.body as? [String: Any], let raw = body["raw"] as? String {
            consumeRaw(raw)
            return
        }
        if let body = message.body as? [String: Any] {
            if let error = body["error"] as? String {
                statusLabel.text = CWL("ZH1 解析失败：") + error
                return
            }
            let material = (body["material"] as? [String: Any]) ?? body
            consume(dictionary: material)
        }
    }

    private func consumeRaw(_ raw: String) {
        var collected: [String: Any] = [:]
        if let data = raw.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) {
            collect(json, into: &collected)
        }
        for key in ["encryptValue", "key", "iv", "hmiBluetoothAddress", "hmiAddress"] {
            if collected[key] == nil, let value = regexValue(raw, key: key) {
                collected[key] = value
            }
        }
        consume(dictionary: collected)
    }

    private func collect(_ node: Any, into values: inout [String: Any]) {
        if let dictionary = node as? [String: Any] {
            for (key, value) in dictionary {
                if values[key] == nil,
                   ["encryptValue", "key", "iv", "hmiBluetoothAddress", "hmiAddress"].contains(key) {
                    values[key] = value
                }
                collect(value, into: &values)
            }
        } else if let array = node as? [Any] {
            for value in array { collect(value, into: &values) }
        }
    }

    private func regexValue(_ text: String, key: String) -> String? {
        let pattern = "\"\(key)\"\\s*:\\s*\"([^\"]+)\""
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private func consume(dictionary: [String: Any]) {
        guard !didSave,
              let tokenText = dictionary["encryptValue"] as? String,
              let keyText = dictionary["key"] as? String,
              let token = decode(tokenText, expected: 64),
              let key = decode(keyText, expected: 32) else { return }
        didSave = true
        let hmi = (dictionary["hmiBluetoothAddress"] as? String) ?? (dictionary["hmiAddress"] as? String)
        ZeehoWakeStore.save(token: token, key: key, hmiAddress: hmi)
        statusLabel.text = CWL("已保存唤醒密钥。")
        onFinished?()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.dismiss(animated: true)
        }
    }

    private func decode(_ text: String, expected: Int) -> Data? {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = Data(base64Encoded: clean), data.count == expected { return data }
        if clean.count == expected * 2,
           let data = ZeehoBleWake.hexData(clean), data.count == expected { return data }
        let utf8 = Data(clean.utf8)
        if utf8.count == expected { return utf8 }
        return nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        statusLabel.text = CWL("网页加载失败：") + error.localizedDescription
    }
}

// MARK: - 原生极核登录（不再依赖 vehicle-info.html）
// 协议参考公开项目 cluck798/ZEEHO 的免抓包登录实现；只做登录/车辆/唤醒材料读取。
private enum ZeehoNativeLoginAPI {
    static let appId = "S7qPWPU1"
    static let appSecret = "c5e0da7f4da28df805694ec3dd1fc6792e9df99d"
    static let appBase = "https://tapi.zeehoev.com"
    static let h5Base = "https://h5.zeehoev.com"
    /// 官方网关默认 Basic 认证（base64 的 mck:123456）；允许用户覆盖。
    static var basicAuth: String {
        let saved = UserDefaults.standard.string(forKey: "zeehoLoginBasicAuth")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return saved.isEmpty ? "bWNrOjEyMzQ1Ng==" : saved
    }

    struct Session { let token: String; let userId: String }
    struct Vehicle { let vin: String; let name: String }
    struct Material { let token: Data; let key: Data; let hmiAddress: String? }

    private struct APIError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func fail(_ message: String) -> APIError { APIError(message: message) }

    static func sendCode(phone: String, completion: @escaping (Result<Void, Error>) -> Void) {
        guard let escaped = phone.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: appBase + "/v1.0/mine/cfmotoservermine/authCode/" + escaped) else {
            completion(.failure(fail("手机号格式不对"))); return
        }
        var headers = gatewayHeaders(url: url, method: "GET", query: "", body: "")
        headers["User-Agent"] = "okhttp/4.9.2"
        request(url: url, method: "GET", headers: headers, body: nil) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let json):
                let code = String(describing: json["code"] ?? "")
                if code == "10000" {
                    completion(.success(Void()))
                } else {
                    completion(.failure(fail(message(from: json) ?? "验证码发送失败")))
                }
            }
        }
    }

    static func login(phone: String, code: String, completion: @escaping (Result<Session, Error>) -> Void) {
        guard let url = URL(string: appBase + "/v1.0/mine/cfmotoservermine/user/loginByPhone") else {
            completion(.failure(fail("登录地址无效"))); return
        }
        let bodyObj: [String: Any] = ["phone": phone, "authCode": code]
        guard let body = try? JSONSerialization.data(withJSONObject: bodyObj) else {
            completion(.failure(fail("登录请求编码失败"))); return
        }
        var headers = gatewayHeaders(url: url, method: "GET", query: "", body: "")
        headers["User-Agent"] = "okhttp/4.9.2"
        // 官方 App 网关用 Basic 认证 + GET 风格签名（POST 也不把 body 计入签名）。
        // 少了 Basic 或按 POST 签名时，服务端仍会回 code=10000，但 tokenInfo 全是 null。
        headers["Authorization"] = "Basic " + basicAuth
        headers["Accept"] = "*/*"
        headers["Accept-Language"] = "zh-CN"
        headers["interfaceversion"] = "2"
        var responseHeaders: [AnyHashable: Any] = [:]
        request(url: url, method: "POST", headers: headers, body: body,
                onHeaders: { responseHeaders = $0 }) { result in
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(let json):
                guard String(describing: json["code"] ?? "") == "10000" else {
                    completion(.failure(fail(message(from: json) ?? "登录失败，验证码有误或已过期"))); return
                }
                let rawData = json["data"]
                let data = (rawData as? [String: Any]) ?? {
                    guard let text = rawData as? String, let bytes = text.data(using: .utf8),
                          let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return [:] }
                    return object
                }()
                let tokenInfo = data["tokenInfo"] as? [String: Any] ?? [:]
                // 1.5.9：有的服务端把 token 放在响应头（Authorization / access_token）。
                let token = tokenFromHeaders(responseHeaders) ?? firstToken(in: json) ?? ""
                guard !token.isEmpty else {
                    let candidate = tokenInfo["access_token"] ?? tokenInfo["accessToken"]
                        ?? data["access_token"] ?? data["accessToken"]
                    let detail: String
                    if let candidate {
                        if candidate is NSNull {
                            detail = CWL("access_token 存在，但值为 null")
                        } else if let text = candidate as? String, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            detail = CWL("access_token 存在，但值为空")
                        } else {
                            detail = CWL("access_token 存在，但类型不是字符串（{1}）", [String(describing: type(of: candidate))])
                        }
                    } else {
                        detail = CWL("没有找到 access_token")
                    }
                    // 只把关键结构带出来：tokenInfo 全量 + data 键名 + 响应头名，避免弹窗被截断。
                    let server = [message(from: json), CWL("code=") + String(describing: json["code"] ?? "-")]
                        .compactMap { $0 }.joined(separator: " · ")
                    let text = CWL("登录成功，但 token 无效：") + detail
                        + "\n" + CWL("服务端：") + server
                        + "\n" + loginStructure(data, headers: responseHeaders)
                    completion(.failure(fail(text))); return
                }
                let userInfo = data["userInfo"] as? [String: Any] ?? [:]
                let userId = String(describing: userInfo["id"] ?? data["id"] ?? data["userId"] ?? tokenInfo["userId"] ?? "")
                completion(.success(Session(token: token, userId: userId == "nil" ? "" : userId)))
            }
        }
    }

    static func vehicles(token: String, userId: String, completion: @escaping (Result<[Vehicle], Error>) -> Void) {
        guard let url = URL(string: appBase + "/v1.0/app/cfmotoserverapp/vehicle/list") else {
            completion(.failure(fail("车辆地址无效"))); return
        }
        var headers = queryHeaders(query: "")
        headers["Authorization"] = "Bearer " + token
        headers["Content-Type"] = "application/json;charset=UTF-8"
        headers["interfaceversion"] = "2"
        if !userId.isEmpty { headers["user_id"] = userId }
        request(url: url, method: "GET", headers: headers, body: nil) { result in
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(let json):
                guard String(describing: json["code"] ?? "") == "10000" else {
                    completion(.failure(fail(message(from: json) ?? "读取车辆失败"))); return
                }
                let raw = json["data"]
                let list: [[String: Any]]
                if let array = raw as? [[String: Any]] { list = array }
                else if let object = raw as? [String: Any],
                        let array = (object["list"] ?? object["records"] ?? object["rows"]) as? [[String: Any]] { list = array }
                else { list = [] }
                let vehicles = list.compactMap { item -> Vehicle? in
                    let vin = String(describing: item["vinNo"] ?? item["frameNo"] ?? item["vin"] ?? "")
                    guard !vin.isEmpty, vin != "nil" else { return nil }
                    let name = String(describing: item["vehicleName"] ?? item["vehicleType"] ?? item["deviceName"] ?? item["name"] ?? "车辆")
                    return Vehicle(vin: vin, name: name == "nil" ? "车辆" : name)
                }
                completion(.success(vehicles))
            }
        }
    }

    static func detail(token: String, userId: String, vin: String, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        let deviceSeed = userId.isEmpty ? vin : userId
        let deviceId = String(abs(deviceSeed.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }), radix: 16)
        let query = "uniqueIdentify=\(deviceId)&phoneDeviceName=ios_\(deviceId)"
        guard let encodedVin = vin.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: appBase + "/v1.0/app/cfmotoserverapp/vehicleHomePageV2/" + encodedVin + "?" + query) else {
            completion(.failure(fail("车辆详情地址无效"))); return
        }
        var headers = queryHeaders(query: query)
        headers["Authorization"] = "Bearer " + token
        headers["interfaceversion"] = "2"
        headers["Accept"] = "*/*"
        headers["Accept-Language"] = "zh-CN"
        headers["appid"] = appId
        headers["x-app-info"] = "MOBILE|iOS|17.5.1|ZEEHO_APP|3.0.5|iPhone|iPhone 15 Pro|1179*2556|\(randomLetters(32).uppercased())|WWAN|iOS"
        request(url: url, method: "GET", headers: headers, body: nil) { result in
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(let json):
                guard String(describing: json["code"] ?? "") == "10000" else {
                    completion(.failure(fail(message(from: json) ?? "读取车辆详情失败"))); return
                }
                guard let data = json["data"] as? [String: Any] else {
                    completion(.failure(fail("车辆详情为空"))); return
                }
                completion(.success(data))
            }
        }
    }

    static func material(from detail: [String: Any]) -> Material? {
        let hmi = firstString(in: detail, keys: ["hmiBluetoothAddress", "hmiAddress", "hmiMacAddress", "hmiMac", "displayAddress"])
        guard let encrypt = firstString(in: detail, keys: ["encryptValue", "bleEncryptValue"]),
              let token = decodeBytes(encrypt, expected: 64),
              let keyText = firstString(in: detail, keys: ["key"]),
              let key = decodeTextBytes(keyText, expected: 32) else { return nil }
        return Material(token: token, key: key, hmiAddress: hmi)
    }

    /// 有的服务端把 token 放在响应头：Authorization / access_token / x-token。
    private static func tokenFromHeaders(_ headers: [AnyHashable: Any]) -> String? {
        for (key, value) in headers {
            let name = String(describing: key).lowercased()
            guard name.contains("token") || name == "authorization" else { continue }
            if let text = value as? String, let token = normalizedToken(text) { return token }
        }
        return nil
    }

    /// 登录诊断：tokenInfo 全量 + data 键名 + 响应头名（不打印敏感值）。
    private static func loginStructure(_ data: [String: Any], headers: [AnyHashable: Any]) -> String {
        var parts: [String] = []
        if let tokenInfo = data["tokenInfo"] {
            parts.append("tokenInfo=" + redactedStructure(tokenInfo))
        } else {
            parts.append("tokenInfo=<缺失>")
        }
        parts.append("dataKeys=" + data.keys.sorted().joined(separator: ","))
        for key in ["firstLogin", "appleStatus", "appleId", "status", "userId"] {
            if let value = data[key] as? String { parts.append("\(key)=\(value)") }
        }
        let headerNames = headers.keys.map { String(describing: $0) }.sorted().joined(separator: ",")
        parts.append("headers=" + (headerNames.isEmpty ? "<空>" : headerNames))
        return CWL("结构：") + parts.joined(separator: "; ")
    }

    /// 脱敏结构：只打印键名、类型和 code/message 这类诊断字段，不打印 token/手机号等值。
    private static func redactedStructure(_ value: Any, depth: Int = 0) -> String {
        guard depth < 3 else { return "…" }
        if let dict = value as? [String: Any] {
            let items = dict.keys.sorted().prefix(32).map { key -> String in
                let lower = key.lowercased()
                let raw = dict[key]!
                // 先判断 null：token 为 null 本身就是诊断信息，不能因为键名敏感就被藏掉。
                if raw is NSNull { return "\(key)=null" }
                if lower.contains("token") || lower.contains("secret") || lower.contains("password")
                    || lower.contains("key") || lower.contains("phone") || lower.contains("huid") {
                    return "\(key)=<hidden:\(type(of: raw))>"
                }
                if let text = raw as? String {
                    if ["code", "message", "msg", "status", "success"].contains(lower) {
                        return "\(key)=\"\(text.prefix(40))\""
                    }
                    return "\(key)=<string:\(text.count)>"
                }
                if let number = raw as? NSNumber {
                    if ["code", "status", "success"].contains(lower) { return "\(key)=\(number)" }
                    return "\(key)=<number>"
                }
                if raw is [String: Any] || raw is [Any] {
                    return "\(key)=\(redactedStructure(raw, depth: depth + 1))"
                }
                return "\(key)=<\(type(of: raw))>"
            }
            return "{" + items.joined(separator: ", ") + "}"
        }
        if let array = value as? [Any] {
            return "[" + array.prefix(3).map { redactedStructure($0, depth: depth + 1) }.joined(separator: ", ") + "]"
        }
        return "<\(type(of: value))>"
    }

    private static func firstToken(in value: Any) -> String? {
        if let dict = value as? [String: Any] {
            for (key, raw) in dict {
                let normalized = key.lowercased().replacingOccurrences(of: "_", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard normalized == "accesstoken" || normalized == "token"
                        || normalized == "authorization" || normalized == "authtoken" else { continue }
                if let token = normalizedToken(raw) { return token }
            }
            for nested in dict.values {
                if let token = firstToken(in: nested) { return token }
            }
        } else if let array = value as? [Any] {
            for nested in array {
                if let token = firstToken(in: nested) { return token }
            }
        } else if let text = value as? String,
                  let data = text.data(using: .utf8),
                  let decoded = try? JSONSerialization.jsonObject(with: data) {
            return firstToken(in: decoded)
        }
        return nil
    }

    private static func normalizedToken(_ value: Any) -> String? {
        if let text = value as? String {
            var token = text.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\u{200B}", with: "")
                .replacingOccurrences(of: "\u{FEFF}", with: "")
            if token.lowercased().hasPrefix("bearer ") {
                token = String(token.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return token.isEmpty ? nil : token
        }
        if let number = value as? NSNumber { return number.stringValue }
        if value is NSNull { return nil }
        return firstToken(in: value)
    }

    private static func firstString(in value: Any, keys: [String]) -> String? {
        if let dict = value as? [String: Any] {
            for key in keys {
                if let string = dict[key] as? String, !string.isEmpty { return string }
            }
            for nested in dict.values {
                if let found = firstString(in: nested, keys: keys) { return found }
            }
        } else if let array = value as? [Any] {
            for nested in array {
                if let found = firstString(in: nested, keys: keys) { return found }
            }
        }
        return nil
    }

    private static func decodeTextBytes(_ text: String, expected: Int) -> Data? {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.utf8.count == expected { return Data(clean.utf8) }
        if let data = Data(base64Encoded: clean), data.count == expected { return data }
        return decodeBytes(clean, expected: expected)
    }

    private static func decodeBytes(_ text: String, expected: Int) -> Data? {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: " ", with: "")
        if clean.count == expected * 2, clean.allSatisfy({ $0.isHexDigit }),
           let data = hexData(clean), data.count == expected { return data }
        if let data = Data(base64Encoded: clean), data.count == expected { return data }
        if let data = Data(base64Encoded: clean + String(repeating: "=", count: (4 - clean.count % 4) % 4)),
           data.count == expected { return data }
        return nil
    }

    private static func hexData(_ text: String) -> Data? {
        var data = Data(); var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2, limitedBy: text.endIndex) ?? text.endIndex
            guard let byte = UInt8(String(text[index..<next]), radix: 16) else { return nil }
            data.append(byte); index = next
        }
        return data
    }

    private static func message(from json: [String: Any]) -> String? {
        if let value = json["message"] as? String, !value.isEmpty { return value }
        if let value = json["msg"] as? String, !value.isEmpty { return value }
        return nil
    }

    private static func gatewayHeaders(url: URL, method: String, query: String, body: String) -> [String: String] {
        let timestamp = Int(Date().timeIntervalSince1970 * 1000)
        let nonce = "\(timestamp)\(randomLetters(16))"
        let param = "appId=\(appId)&nonce=\(nonce)&timestamp=\(timestamp)"
        let prefix: String
        if method.uppercased() == "GET" {
            let origin = (url.scheme ?? "https") + "://" + (url.host ?? "tapi.zeehoev.com")
            prefix = origin + url.path + (query.isEmpty ? "" : "?" + query)
        } else {
            prefix = query + body
        }
        let signature = md5Hex(sha1Hex(prefix + param + appSecret))
        return [
            "Content-Type": "application/json;charset=UTF-8",
            "User-Agent": "okhttp/4.9.2",
            "cfmoto-x-param": param,
            "cfmoto-x-sign": signature,
            "cfmoto-x-sign-type": "0",
            "timestamp": String(timestamp),
            "nonce": nonce,
            "signature": signature
        ]
    }

    private static func queryHeaders(query: String) -> [String: String] {
        let timestamp = Int(Date().timeIntervalSince1970 * 1000)
        let nonce = "\(timestamp)\(randomLetters(16))"
        let param = "appId=\(appId)&nonce=\(nonce)&timestamp=\(timestamp)"
        let signature = md5Hex(sha1Hex(query + param + appSecret))
        return [
            "Content-Type": "application/json;charset=UTF-8",
            "cfmoto-x-param": param,
            "cfmoto-x-sign": signature,
            "cfmoto-x-sign-type": "0",
            "timestamp": String(timestamp),
            "nonce": nonce,
            "signature": signature
        ]
    }

    private static func request(url: URL, method: String, headers: [String: String], body: Data?,
                                onHeaders: (([AnyHashable: Any]) -> Void)? = nil,
                                completion: @escaping (Result<[String: Any], Error>) -> Void) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = 20
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let http = response as? HTTPURLResponse { onHeaders?(http.allHeaderFields) }
            if let error { completion(.failure(error)); return }
            guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion(.failure(fail("服务器返回不是 JSON"))); return
            }
            completion(.success(json))
        }.resume()
    }

    private static func randomLetters(_ count: Int) -> String {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<count).map { _ in letters.randomElement()! })
    }

    private static func sha1Hex(_ string: String) -> String {
        let data = Data(string.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        data.withUnsafeBytes { _ = CC_SHA1($0.baseAddress, CC_LONG(data.count), &digest) }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func md5Hex(_ string: String) -> String {
        let data = Data(string.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { _ = CC_MD5($0.baseAddress, CC_LONG(data.count), &digest) }
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Wi-Fi 二维码 / 一键加入
import AVFoundation
import Foundation
import NetworkExtension
import UIKit

/// 仪表热点：从投屏二维码里解析 SSID/密码，并尝试一键加入。
/// 解析兼容标准 WIFI: 二维码和 Carbit/MotoPlay 链接（?ssid=…&pwd=…）。
enum WiFiJoin {
    struct Credentials: Equatable {
        var ssid: String
        var password: String
    }

    static func parse(_ raw: String) -> Credentials? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.uppercased().hasPrefix("WIFI:") {
            var ssid = "", pwd = ""
            for part in text.dropFirst(5).components(separatedBy: ";") {
                if part.hasPrefix("S:") { ssid = String(part.dropFirst(2)) }
                if part.hasPrefix("P:") { pwd = String(part.dropFirst(2)) }
            }
            return ssid.isEmpty ? nil : Credentials(ssid: ssid, password: pwd)
        }
        let query: String
        if let q = URLComponents(string: text)?.percentEncodedQuery { query = q }
        else if let i = text.firstIndex(of: "?") { query = String(text[text.index(after: i)...]) }
        else { query = text }
        var map: [String: String] = [:]
        for pair in query.components(separatedBy: "&") {
            let kv = pair.components(separatedBy: "=")
            guard kv.count >= 2 else { continue }
            let value = kv.dropFirst().joined(separator: "=")
            map[kv[0].lowercased()] = value.removingPercentEncoding ?? value
        }
        let ssid = map["ssid"] ?? map["s"] ?? map["name"] ?? map["wifi"] ?? ""
        let pwd = map["pwd"] ?? map["password"] ?? map["pass"] ?? map["p"] ?? ""
        return ssid.isEmpty ? nil : Credentials(ssid: ssid, password: pwd)
    }

    static func currentSSID() async -> String? {
        await withCheckedContinuation { continuation in
            NEHotspotNetwork.fetchCurrent { continuation.resume(returning: $0?.ssid) }
        }
    }

    /// 返回 (是否成功, 给用户看的说明)。没有 Hotspot entitlement 时返回失败+兜底文案。
    static func join(_ credentials: Credentials) async -> (Bool, String) {
        if let current = await currentSSID(), current == credentials.ssid {
            return (true, CWL("已连接仪表热点 {1}", [credentials.ssid]))
        }
        let configuration = credentials.password.isEmpty
            ? NEHotspotConfiguration(ssid: credentials.ssid)
            : NEHotspotConfiguration(ssid: credentials.ssid, passphrase: credentials.password, isWEP: false)
        configuration.joinOnce = false
        let error: Error? = await withCheckedContinuation { continuation in
            NEHotspotConfigurationManager.shared.apply(configuration) { continuation.resume(returning: $0) }
        }
        if let error = error as NSError?,
           !(error.domain == NEHotspotConfigurationErrorDomain
             && error.code == NEHotspotConfigurationError.alreadyAssociated.rawValue) {
            return (false, CWL("一键加入失败：{1}（可到系统 Wi-Fi 里手动加入 {2}）",
                               [error.localizedDescription, credentials.ssid]))
        }
        for _ in 0..<20 {
            if let current = await currentSSID(), current == credentials.ssid { break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return (true, CWL("已连接仪表热点 {1}", [credentials.ssid]))
    }
}

/// 扫仪表投屏页的二维码。
final class WiFiQRScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    private let session = AVCaptureSession()
    private var preview: AVCaptureVideoPreviewLayer?
    private var handled = false

    override func viewDidLoad() {
        super.viewDidLoad()
        title = CWL("扫仪表二维码")
        view.backgroundColor = .black
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: CWL("取消"), style: .plain, target: self, action: #selector(cancel))
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        view.layer.addSublayer(layer)
        preview = layer
        DispatchQueue.global(qos: .userInitiated).async { [session] in session.startRunning() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        session.stopRunning()
    }

    @objc private func cancel() { dismiss(animated: true) }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard !handled, let text = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
        handled = true
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        onCode?(text)
    }
}


// MARK: - 极核 FFE0 遥测探测（只读）

/// 扫描极核 I6328A BLE-485 透传模块（FFE0/FFE1/FFE2），订阅 FFE2 并解析 CF 帧。
/// 只读：不写 FFE1，不影响投屏。原厂车通常没有这个模块，扫不到是正常的。
final class ZeehoTelemetryProbe: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let serviceUUID = CBUUID(string: "FFE0")
    static let writeUUID = CBUUID(string: "FFE1")
    static let notifyUUID = CBUUID(string: "FFE2")

    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var buffer = Data()
    private var frames = 0
    private var finished = false
    private var timeout: DispatchWorkItem?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func start() {
        finished = false
        frames = 0
        buffer.removeAll()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.finished, self.peripheral == nil else { return }
            self.finished = true
            self.central.stopScan()
            self.onState?(CWL("12 秒内没有扫到 FFE0 遥测模块（原厂车通常没有）"))
        }
        timeout = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: item)
        if central.state == .poweredOn { scan() }
    }

    func stop() {
        finished = true
        timeout?.cancel(); timeout = nil
        central?.stopScan()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        onState?(CWL("已停止"))
    }

    private func scan() {
        central.stopScan()
        onLog?(CWL("[FFE0] 扫描遥测模块…"))
        onState?(CWL("正在扫描 FFE0…"))
        central.scanForPeripherals(withServices: [Self.serviceUUID],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if !finished, timeout != nil { scan() }
        case .poweredOff:
            onState?(CWL("蓝牙未打开"))
        case .unauthorized:
            onState?(CWL("蓝牙权限被拒绝"))
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard self.peripheral == nil else { return }
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? "未命名"
        onLog?(CWL("[FFE0] 找到 {1}（{2} dBm），连接中…", [name, String(RSSI.intValue)]))
        onState?(CWL("找到 ") + name + CWL("，连接中…"))
        central.stopScan()
        timeout?.cancel(); timeout = nil
        self.peripheral = peripheral
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        onLog?(CWL("[FFE0] 已连接，发现服务…"))
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        onState?(CWL("连接失败：") + (error?.localizedDescription ?? CWL("未知")))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if !finished { onState?(CWL("遥测模块已断开")) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil,
              let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            onState?(CWL("没有 FFE0 服务"))
            return
        }
        peripheral.discoverCharacteristics([Self.writeUUID, Self.notifyUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil,
              let notify = service.characteristics?.first(where: { $0.uuid == Self.notifyUUID }) else {
            onState?(CWL("没有 FFE2 通知特征"))
            return
        }
        peripheral.setNotifyValue(true, for: notify)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, characteristic.isNotifying else {
            onState?(CWL("订阅通知失败"))
            return
        }
        onState?(CWL("已订阅 FFE2，等待 CF 帧…"))
        onLog?(CWL("[FFE0] 通知已开启"))
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let value = characteristic.value, !value.isEmpty else { return }
        buffer.append(value)
        let bytes = [UInt8](buffer)
        var i = 0
        while i + 7 <= bytes.count {
            guard bytes[i] == 0x43, bytes[i + 1] == 0x46 else { i += 1; continue }
            let length = Int(bytes[i + 3])
            let total = 7 + length
            guard i + total <= bytes.count else { break }
            guard bytes[i + total - 2] == 0x45, bytes[i + total - 1] == 0x44 else { i += 1; continue }
            frames += 1
            let addr = bytes[i + 2]
            if frames <= 10 || frames % 50 == 0 {
                let payload = bytes[i..<min(i + 48, i + total)].map { String(format: "%02x", $0) }.joined(separator: " ")
                onLog?(CWL("[FFE0] #{1} addr=0x{2} len={3} {4}",
                            [String(frames), String(format: "%02X", addr), String(length), payload]))
            }
            i += total
        }
        buffer = Data(bytes[min(i, bytes.count)...])
        if buffer.count > 4096 { buffer.removeAll(keepingCapacity: true) }
    }
}

// MARK: - 绑定 BLE 全服务枚举（只读）

/// 连接已绑定的仪表 BLE，枚举全部服务/特征，读取可读值、订阅通知几秒后退出。
/// 只读，用于找「屏幕/电源状态」这类隐藏特征。
final class ZeehoBleGattDump: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private let identifier: UUID
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var finished = false
    private var timeout: DispatchWorkItem?
    var onLog: ((String) -> Void)?
    var onFinish: (() -> Void)?

    init(identifier: UUID) {
        self.identifier = identifier
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func start() {
        let item = DispatchWorkItem { [weak self] in self?.finish("超时") }
        timeout = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 90, execute: item)
        if central.state == .poweredOn { connect() }
    }

    func stop() { finish("已停止") }

    private func connect() {
        guard !finished else { return }
        guard let peripheral = central.retrievePeripherals(withIdentifiers: [identifier]).first else {
            finish("绑定的蓝牙不在系统里"); return
        }
        self.peripheral = peripheral
        peripheral.delegate = self
        onLog?("连接 \(peripheral.name ?? "设备")…")
        central.connect(peripheral, options: nil)
    }

    private func finish(_ reason: String) {
        guard !finished else { return }
        finished = true
        timeout?.cancel(); timeout = nil
        central?.stopScan()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        onLog?("枚举结束（\(reason)）")
        onFinish?()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn, peripheral == nil, !finished { connect() }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        onLog?("已连接，枚举全部服务…")
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        finish("连接失败：\(error?.localizedDescription ?? "未知")")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        finish("已断开")
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services, !services.isEmpty else {
            finish("没有服务"); return
        }
        for service in services {
            onLog?("服务 \(service.uuid.uuidString)")
            peripheral.discoverCharacteristics(nil, for: service)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in self?.finish("60 秒观察结束") }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil else { return }
        for characteristic in service.characteristics ?? [] {
            let props = characteristic.properties
            var flags: [String] = []
            if props.contains(.read) { flags.append("read") }
            if props.contains(.write) { flags.append("write") }
            if props.contains(.writeWithoutResponse) { flags.append("writeNR") }
            if props.contains(.notify) { flags.append("notify") }
            if props.contains(.indicate) { flags.append("indicate") }
            onLog?("  特征 \(characteristic.uuid.uuidString) [\(flags.joined(separator: ","))]")
            if props.contains(.read) { peripheral.readValue(for: characteristic) }
            if props.contains(.notify) || props.contains(.indicate) {
                peripheral.setNotifyValue(true, for: characteristic)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value, !data.isEmpty else { return }
        let hex = data.prefix(32).map { String(format: "%02x", $0) }.joined(separator: " ")
        onLog?("  值 \(characteristic.uuid.uuidString) = \(hex)（\(data.count) 字节）")
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error { onLog?("  订阅失败 \(characteristic.uuid.uuidString)：\(error.localizedDescription)") }
    }
}

// MARK: - 诊断上传（1.5.22）

// MARK: - 极核车型目录（系列 → 型号）

enum SimpleZip {
    static func archive(entries: [(name: String, data: Data)]) -> Data {
        var out = Data()
        var central = Data()
        let (dosTime, dosDate) = dosStamp(Date())

        for entry in entries {
            let name = Data(entry.name.utf8)
            let crc = crc32(entry.data)
            let offset = UInt32(out.count)
            let originalSize = UInt32(entry.data.count)
            // 1.5.36：deflate 产出过坏包，诊断包必须保持 store（ProjectChecks 强制）。
            let payload = entry.data
            let method: UInt16 = 0
            let packedSize = UInt32(payload.count)

            out.append(le32(0x0403_4b50))
            out.append(le16(20))
            out.append(le16(0x0800))          // UTF-8 文件名
            out.append(le16(method))
            out.append(le16(dosTime))
            out.append(le16(dosDate))
            out.append(le32(crc))
            out.append(le32(packedSize))
            out.append(le32(originalSize))
            out.append(le16(UInt16(name.count)))
            out.append(le16(0))
            out.append(name)
            out.append(payload)

            central.append(le32(0x0201_4b50))
            central.append(le16(20))
            central.append(le16(20))
            central.append(le16(0x0800))
            central.append(le16(method))
            central.append(le16(dosTime))
            central.append(le16(dosDate))
            central.append(le32(crc))
            central.append(le32(packedSize))
            central.append(le32(originalSize))
            central.append(le16(UInt16(name.count)))
            central.append(le16(0))
            central.append(le16(0))
            central.append(le16(0))
            central.append(le16(0))
            central.append(le32(0))
            central.append(le32(offset))
            central.append(name)
        }

        let centralOffset = UInt32(out.count)
        out.append(central)
        out.append(le32(0x0605_4b50))
        out.append(le16(0))
        out.append(le16(0))
        out.append(le16(UInt16(entries.count)))
        out.append(le16(UInt16(entries.count)))
        out.append(le32(UInt32(central.count)))
        out.append(le32(centralOffset))
        out.append(le16(0))
        return out
    }

    /// zlib 输出去掉 2 字节头和 4 字节 adler32，得到 ZIP method 8 需要的 raw deflate。
    private static func deflate(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        var destination = [UInt8](repeating: 0, count: data.count + data.count / 1000 + 64)
        let count = data.withUnsafeBytes { source -> Int in
            guard let src = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return destination.withUnsafeMutableBufferPointer { dst in
                compression_encode_buffer(dst.baseAddress!, dst.count, src, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard count > 6 else { return nil }
        return Data(destination[2..<(count - 4)])
    }

    private static func dosStamp(_ date: Date) -> (UInt16, UInt16) {
        let comps = Calendar(identifier: .gregorian).dateComponents(in: .current, from: date)
        let year = max(1980, comps.year ?? 1980)
        let hour = comps.hour ?? 0
        let minute = comps.minute ?? 0
        let second = comps.second ?? 0
        let month = comps.month ?? 1
        let dayValue = comps.day ?? 1
        let time = UInt16((hour << 11) | (minute << 5) | (second / 2))
        let day = UInt16(((year - 1980) << 9) | (month << 5) | dayValue)
        return (time, day)
    }

    private static func le16(_ value: UInt16) -> Data {
        Data([UInt8(value & 0xff), UInt8((value >> 8) & 0xff)])
    }

    private static func le32(_ value: UInt32) -> Data {
        Data([UInt8(value & 0xff), UInt8((value >> 8) & 0xff),
              UInt8((value >> 16) & 0xff), UInt8((value >> 24) & 0xff)])
    }

    private static let crcTable: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 {
            value = (value & 1) != 0 ? (0xedb8_8320 ^ (value >> 1)) : (value >> 1)
        }
        return value
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xffff_ffff
        for byte in data {
            crc = (crc >> 8) ^ crcTable[Int((crc ^ UInt32(byte)) & 0xff)]
        }
        return crc ^ 0xffff_ffff
    }
}

// MARK: - 上传（失败落盘，联网后重试）

final class DiagnosticUploader {
    static let shared = DiagnosticUploader()

    private let pendingDir: URL
    private let queue = DispatchQueue(label: "carwithin.diagnostic.upload")
    private var uploading = false

    private init() {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        pendingDir = base.appendingPathComponent("DiagnosticUploads", isDirectory: true)
        try? FileManager.default.createDirectory(at: pendingDir, withIntermediateDirectories: true)
    }

    var pendingCount: Int {
        (try? FileManager.default.contentsOfDirectory(at: pendingDir, includingPropertiesForKeys: nil))?.count ?? 0
    }

    func savePending(zipName: String, zip: Data) {
        let url = pendingDir.appendingPathComponent(zipName)
        try? zip.write(to: url)
        // 只保留最近 5 份诊断包，避免占空间。
        if let files = try? FileManager.default.contentsOfDirectory(at: pendingDir, includingPropertiesForKeys: [.contentModificationDateKey], options: []) {
            let zips = files.filter { $0.pathExtension == "zip" }
                .sorted {
                    let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                    let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                    return a > b
                }
            for extra in zips.dropFirst(5) { try? FileManager.default.removeItem(at: extra) }
        }
    }

    func upload(zipName: String, zip: Data, completion: @escaping (Result<String, Error>) -> Void) {
        var request = URLRequest(url: ZeehoModelCatalog.uploadURL)
        request.httpMethod = "PUT"
        request.setValue(ZeehoModelCatalog.uploadToken, forHTTPHeaderField: "X-Token")
        request.setValue("application/zip", forHTTPHeaderField: "Content-Type")
        let query = zipName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? zipName
        guard let url = URL(string: ZeehoModelCatalog.uploadURL.absoluteString + "?name=" + query) else {
            completion(.failure(NSError(domain: "CarWithin", code: -2,
                                        userInfo: [NSLocalizedDescriptionKey: "上传地址无效"])))
            return
        }
        request.url = url
        request.timeoutInterval = 60

        let task = URLSession.shared.uploadTask(with: request, from: zip) { data, response, error in
            if let error {
                completion(.failure(error)); return
            }
            guard let http = response as? HTTPURLResponse else {
                completion(.failure(NSError(domain: "CarWithin", code: -1,
                                            userInfo: [NSLocalizedDescriptionKey: "没有服务器响应"])))
                return
            }
            guard (200..<300).contains(http.statusCode) else {
                completion(.failure(NSError(domain: "CarWithin", code: http.statusCode,
                                            userInfo: [NSLocalizedDescriptionKey: "服务器返回 \(http.statusCode)"])))
                return
            }
            let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let id = Self.identifier(from: body)
            completion(.success(id))
        }
        task.resume()
    }

    private static func identifier(from json: String) -> String {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["id"] as? String else {
            return String(json.prefix(8))
        }
        return id
    }

    /// 启动或回到前台时调用：把保存过的诊断包按时间顺序补传。
    func retryPending() {
        queue.async { [weak self] in
            guard let self, !self.uploading else { return }
            guard let files = try? FileManager.default.contentsOfDirectory(at: self.pendingDir,
                                                                           includingPropertiesForKeys: nil) else { return }
            let zips = files.filter { $0.pathExtension == "zip" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            guard !zips.isEmpty else { return }
            self.uploading = true
            self.uploadNext(zips, index: 0)
        }
    }

    private func uploadNext(_ files: [URL], index: Int) {
        guard index < files.count else {
            uploading = false
            return
        }
        let url = files[index]
        guard let data = try? Data(contentsOf: url) else {
            try? FileManager.default.removeItem(at: url)
            uploadNext(files, index: index + 1)
            return
        }
        upload(zipName: url.lastPathComponent, zip: data) { [weak self] result in
            guard let self else { return }
            if case .success = result {
                try? FileManager.default.removeItem(at: url)
            }
            self.uploadNext(files, index: index + 1)
        }
    }
}

// MARK: - 车型选择（系列 → 型号）

final class ZeehoModelPickerController: UITableViewController {
    var onPick: ((String) -> Void)?
    var selected: String?

    init(selected: String?) {
        self.selected = selected
        super.init(style: .insetGrouped)
        title = CWL("选择车型")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: CWL("取消"), style: .plain,
                                                           target: self, action: #selector(cancel))
    }

    @objc private func cancel() {
        dismiss(animated: true)
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        ZeehoModelCatalog.series.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        ZeehoModelCatalog.series[section].title
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        ZeehoModelCatalog.series[section].variants.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        let variant = ZeehoModelCatalog.series[indexPath.section].variants[indexPath.row]
        cell.textLabel?.text = ZeehoModelCatalog.display(variant)
        cell.accessoryType = variant == selected ? .checkmark : .none
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        let variant = ZeehoModelCatalog.series[indexPath.section].variants[indexPath.row]
        onPick?(variant)
        dismiss(animated: true)
    }
}


// MARK: - CastFlowState（App 内副本，工程文件暂未引用 Core 版本）

/// 投屏生命周期状态机：把「预检 / 启动 / 投屏中 / 恢复 / 等待」收成单一 owner。
/// 目的：不再用散落的布尔标志互相打架；异步回调带 token，过期回调直接丢弃。
public enum CastPhase: String, Equatable, Sendable {
    case idle
    case preflight
    case starting
    case streaming
    case recovering
    case waiting
    case failed
}

public struct CastAttemptToken: Equatable, Sendable {
    public let raw: UUID
}

public struct CastTransition: Equatable, Sendable {
    public let from: CastPhase
    public let to: CastPhase
    public let reason: String
}

public final class CastFlowState {
    public private(set) var phase: CastPhase = .idle
    public private(set) var attempt: Int = 0
    private var currentToken = UUID()

    public init() {}

    public var token: CastAttemptToken { CastAttemptToken(raw: currentToken) }

    /// 开始一次启动；只有在 idle / failed / waiting 接受。
    @discardableResult
    public func start(reason: String) -> CastTransition? {
        guard phase == .idle || phase == .failed || phase == .waiting else { return nil }
        attempt = 1
        currentToken = UUID()
        return move(to: .preflight, reason: reason)
    }

    /// 预检通过，进入启动阶段。
    @discardableResult
    public func preflightPassed(reason: String) -> CastTransition? {
        guard phase == .preflight else { return nil }
        return move(to: .starting, reason: reason)
    }

    /// 预检失败：还有重试机会留在 preflight，否则 failed。
    @discardableResult
    public func preflightFailed(reason: String, retryLeft: Bool) -> CastTransition? {
        guard phase == .preflight else { return nil }
        if retryLeft { return move(to: .preflight, reason: reason + "（重试）") }
        return move(to: .failed, reason: reason)
    }

    /// 输出链路建立，进入投屏中。
    @discardableResult
    public func connected(reason: String) -> CastTransition? {
        guard phase == .starting else { return nil }
        return move(to: .streaming, reason: reason)
    }

    /// 投屏中断，进入恢复。
    @discardableResult
    public func linkLost(reason: String) -> CastTransition? {
        guard phase == .streaming else { return nil }
        return move(to: .recovering, reason: reason)
    }

    /// 进入等待（例如蓝牙断开、用户离开仪表网络）。
    @discardableResult
    public func wait(reason: String) -> CastTransition? {
        guard phase == .streaming || phase == .starting else { return nil }
        return move(to: .waiting, reason: reason)
    }

    /// 重连一次：token 更换，旧回调作废；超过上限直接 failed。
    @discardableResult
    public func retry(maxAttempts: Int, reason: String) -> CastTransition? {
        guard phase == .recovering || phase == .waiting else { return nil }
        guard attempt < maxAttempts else {
            return move(to: .failed, reason: reason + "（重试用尽）")
        }
        attempt += 1
        currentToken = UUID()
        return move(to: .preflight, reason: reason)
    }

    /// 停止：任何状态都回到 idle，并让旧 token 失效。
    @discardableResult
    public func stop(reason: String) -> CastTransition? {
        guard phase != .idle else { return nil }
        attempt = 0
        currentToken = UUID()
        return move(to: .idle, reason: reason)
    }

    /// 异步回调先验 token，过期直接忽略。
    public func isCurrent(_ token: CastAttemptToken) -> Bool {
        token.raw == currentToken
    }

    private func move(to next: CastPhase, reason: String) -> CastTransition {
        let transition = CastTransition(from: phase, to: next, reason: reason)
        phase = next
        return transition
    }
}


// MARK: - 一键提交 BUG 和建议

final class BugReportViewController: UIViewController, UITextViewDelegate {
    var onSubmit: ((String, String) -> Void)?

    private var selectedModel: String?
    private let modelButton = UIButton(type: .system)
    private let textView = UITextView()
    private let placeholder = UILabel()
    private let submitButton = UIButton(type: .system)

    init(selected: String?) {
        self.selectedModel = selected
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        let dim = UIView()
        dim.backgroundColor = UIColor.black.withAlphaComponent(0.28)
        dim.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(dim)
        let card = UIView()
        card.backgroundColor = .systemBackground
        card.layer.cornerRadius = 22
        card.layer.cornerCurve = .continuous
        card.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)

        // 1.5.84：改弹窗样式，复用一键诊断的三段式卡片（顶部/内容/底部）。
        let titleLabel = UILabel()
        titleLabel.text = CWL("一键提交BUG和建议")
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        let close = UIButton(type: .system)
        close.setTitle("×", for: .normal)
        close.titleLabel?.font = .systemFont(ofSize: 24, weight: .medium)
        close.addTarget(self, action: #selector(cancel), for: .touchUpInside)
        let header = UIStackView(arrangedSubviews: [titleLabel, UIView(), close])
        header.axis = .horizontal
        header.alignment = .center

        let modelLabel = UILabel()
        modelLabel.text = CWL("车型（必选）")
        modelLabel.font = .systemFont(ofSize: 12)
        modelLabel.textColor = .secondaryLabel

        modelButton.contentHorizontalAlignment = .leading
        var config = UIButton.Configuration.gray()
        config.title = selectedModel.map(ZeehoModelCatalog.display) ?? CWL("点击选择车型")
        config.image = UIImage(systemName: "chevron.right")
        config.imagePlacement = .trailing
        config.imagePadding = 8
        config.cornerStyle = .medium
        modelButton.configuration = config
        // 1.5.86：复用诊断面板的车型下拉菜单（系列二级菜单 + 手动输入）。
        installModelMenu()

        let issueLabel = UILabel()
        issueLabel.text = CWL("问题描述（必填）")
        issueLabel.font = .systemFont(ofSize: 12)
        issueLabel.textColor = .secondaryLabel

        textView.font = .systemFont(ofSize: 13.5)
        textView.backgroundColor = .systemBackground
        textView.layer.cornerRadius = 10
        textView.textContainerInset = UIEdgeInsets(top: 10, left: 8, bottom: 10, right: 8)
        textView.delegate = self
        textView.heightAnchor.constraint(equalToConstant: 150).isActive = true

        placeholder.text = CWL("例如：启动后仪表黑屏；或希望增加的功能")
        placeholder.font = .systemFont(ofSize: 13.5)
        placeholder.textColor = .placeholderText
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        textView.addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.topAnchor.constraint(equalTo: textView.topAnchor, constant: 12),
            placeholder.leadingAnchor.constraint(equalTo: textView.leadingAnchor, constant: 12),
            placeholder.trailingAnchor.constraint(equalTo: textView.trailingAnchor, constant: -12)
        ])

        let contentStack = UIStackView(arrangedSubviews: [modelLabel, modelButton, issueLabel, textView])
        contentStack.axis = .vertical
        contentStack.spacing = 8
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        let contentHost = UIView()
        contentHost.backgroundColor = .secondarySystemBackground
        contentHost.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: contentHost.topAnchor, constant: 8),
            contentStack.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor, constant: 8),
            contentStack.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: -8),
            contentStack.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor, constant: -8)
        ])

        submitButton.setTitle(CWL("提交"), for: .normal)
        submitButton.configuration = .filled()
        submitButton.configuration?.cornerStyle = .large
        submitButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 20, bottom: 12, trailing: 20)
        submitButton.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        submitButton.addTarget(self, action: #selector(submit), for: .touchUpInside)
        let cancelButton = UIButton(type: .system)
        cancelButton.setTitle(CWL("取消"), for: .normal)
        cancelButton.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        cancelButton.layer.borderWidth = 1
        cancelButton.layer.borderColor = UIColor.systemGray4.cgColor
        cancelButton.layer.cornerRadius = 10
        cancelButton.addTarget(self, action: #selector(cancel), for: .touchUpInside)
        let buttons = UIStackView(arrangedSubviews: [cancelButton, submitButton])
        buttons.axis = .horizontal
        buttons.spacing = 12
        buttons.distribution = .fillEqually

        let body = UIStackView(arrangedSubviews: [header, contentHost, buttons])
        body.axis = .vertical
        body.spacing = 10
        body.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(body)
        NSLayoutConstraint.activate([
            dim.topAnchor.constraint(equalTo: view.topAnchor),
            dim.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            dim.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            dim.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            card.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            card.widthAnchor.constraint(equalToConstant: 340),
            card.heightAnchor.constraint(lessThanOrEqualTo: view.heightAnchor, multiplier: 0.80),
            body.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            body.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            body.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            body.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
            header.heightAnchor.constraint(equalToConstant: 34),
            close.widthAnchor.constraint(equalToConstant: 30),
            buttons.heightAnchor.constraint(equalToConstant: 44)
        ])
    }

    @objc private func cancel() { dismiss(animated: true) }

    /// 1.5.86：车型下拉菜单（系列 → 款式）+ 手动输入。
    private func installModelMenu() {
        let seriesMenus: [UIMenu] = ZeehoModelCatalog.series.map { series in
            UIMenu(title: series.title, children: series.variants.map { variant in
                UIAction(title: variant) { [weak self] _ in self?.pickModel(variant) }
            })
        }
        let manual = UIAction(title: CWL("手动输入车型…")) { [weak self] _ in self?.promptManualModel() }
        modelButton.menu = UIMenu(title: CWL("选择车型"), children: seriesMenus + [manual])
        modelButton.showsMenuAsPrimaryAction = true
    }

    private func pickModel(_ variant: String) {
        selectedModel = variant
        modelButton.configuration?.title = ZeehoModelCatalog.display(variant)
    }

    private func promptManualModel() {
        let alert = UIAlertController(title: CWL("手动输入车型"),
                                      message: CWL("请输入具体车型，例如 AE4 SE+ / AE5i Pro"),
                                      preferredStyle: .alert)
        alert.addTextField { $0.placeholder = "AE4 SE+" }
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: CWL("确定"), style: .default) { [weak self, weak alert] _ in
            let text = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            self?.selectedModel = text
            self?.modelButton.configuration?.title = text
        })
        present(alert, animated: true)
    }

    func textViewDidChange(_ textView: UITextView) {
        placeholder.isHidden = !textView.text.isEmpty
    }

    @objc private func submit() {
        guard let model = selectedModel else {
            let alert = UIAlertController(title: CWL("请选择车型"), message: CWL("车型是必选项。"), preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: CWL("好"), style: .default))
            present(alert, animated: true)
            return
        }
        let issue = textView.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !issue.isEmpty else {
            let alert = UIAlertController(title: CWL("请填写问题描述"), message: CWL("简单写一句现象即可。"), preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: CWL("好"), style: .default))
            present(alert, animated: true)
            return
        }
        dismiss(animated: true) { [weak self] in
            self?.onSubmit?(model, issue)
        }
    }
}

// MARK: - 应用更新（自有服务器）


/// 1.6.0：版本记录改为「按大版本归类」的内置摘要——离线也能看，不再逐条拉历史。
final class VersionHistoryViewController: UITableViewController {
    private struct Group {
        let title: String
        let isCurrent: Bool
        let items: [String]
    }

    private static let groups: [Group] = [
        Group(title: "1.6.X", isCurrent: true, items: [
            "弹窗重做：分段配色、滚动条、点外面可关闭",
            "诊断文案改人话，5 分钟稳定性可选",
            "故障诊断：失败组逐档探测并回传数据",
            "诊断首帧失败时自动降画质重试",
            "进度条改为真实进度 + 流动光",
            "版本号改为 1.6.0 起，构建号连续递增",
            "版本记录改为大版本摘要"
        ]),
        Group(title: "1.5.X", isCurrent: false, items: [
            "极核全系自适应，AE8 备用通道打通",
            "一键诊断 30 多步 + 车机黑底诊断页",
            "故障排查 10 组组合，自动上传诊断包",
            "投屏更稳：断线自愈、首帧重试、失败降档",
            "车把按键：长按连发、同键去重、星键三档",
            "检查更新 + 应用内下载：续传、校验",
            "界面：四弹窗统一、未投屏底图、注意事项"
        ]),
        Group(title: "1.4.X", isCurrent: false, items: [
            "车把按键全部打通，加按键映射页",
            "开场动画：每次播 / 只播一次",
            "自动启动门禁 + 蓝牙预设绑定",
            "登录改为手机号 + 验证码",
            "AE8 完整握手后再投屏",
            "后台保活加固"
        ]),
        Group(title: "1.3.X", isCurrent: false, items: [
            "换官方最新底包重做",
            "车型按仪表上报自动匹配，全系自适应",
            "新增 AE4 MAX / AE5i Pro / AE4 Pro / AE8",
            "出画修复：自动换编码、换握手、1600×770",
            "断线重试撑 3 分钟，后台保活两档",
            "修掉长时间投屏内存暴涨",
            "自动抓包，补车型与版本信息",
            "声音可选手机 / 仪表"
        ]),
        Group(title: "1.2.X", isCurrent: false, items: [
            "加入仪表识别",
            "自动重连，最多 5 次",
            "日志带版本号",
            "提示改大白话，失败给诊断摘要"
        ]),
        Group(title: "1.1.X", isCurrent: false, items: [
            "内置 MFi 身份",
            "车型改两级菜单，加快捷输出",
            "连上才显示画面，全屏可退出",
            "手动填 IP、日志导出、状态行"
        ]),
        Group(title: "1.0.X", isCurrent: false, items: [
            "新增 2048×968 档",
            "帧率 / 码率 / 画质可调，支持 45 / 50 帧",
            "加入输入诊断"
        ])
    ]

    /// 当前展开的分组；默认只展开「当前大版本」。
    private var expanded: Set<Int> = [0]

    init() {
        super.init(style: .insetGrouped)
        title = CWL("版本记录")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: CWL("完成"), style: .done,
                                                            target: self, action: #selector(closePanel))
        tableView.sectionHeaderHeight = 42
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 40
    }

    @objc private func closePanel() { dismiss(animated: true) }

    override func numberOfSections(in tableView: UITableView) -> Int { Self.groups.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        expanded.contains(section) ? Self.groups[section].items.count : 0
    }

    override func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        let group = Self.groups[section]
        let button = UIButton(type: .system)
        var config = UIButton.Configuration.plain()
        config.title = group.title + (group.isCurrent ? "  " + CWL("当前") : "")
        config.image = UIImage(systemName: expanded.contains(section) ? "chevron.down" : "chevron.right")
        config.imagePlacement = .trailing
        config.imagePadding = 8
        config.baseForegroundColor = group.isCurrent ? .systemBlue : .label
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8)
        button.configuration = config
        button.contentHorizontalAlignment = .leading
        button.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        button.tag = section
        button.addTarget(self, action: #selector(toggleSection(_:)), for: .touchUpInside)
        return button
    }

    @objc private func toggleSection(_ sender: UIButton) {
        let section = sender.tag
        guard Self.groups.indices.contains(section) else { return }
        if expanded.contains(section) { expanded.remove(section) } else { expanded.insert(section) }
        tableView.reloadSections(IndexSet(integer: section), with: .automatic)
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.textLabel?.text = "· " + Self.groups[indexPath.section].items[indexPath.row]
        cell.textLabel?.numberOfLines = 0
        cell.textLabel?.font = .preferredFont(forTextStyle: .subheadline)
        cell.textLabel?.textColor = .secondaryLabel
        cell.selectionStyle = .none
        return cell
    }
}

// MARK: - 结构化事件日志（1.5.29）

/// 固定字段的 JSONL 事件环形缓冲；上传诊断时导出 events.jsonl。
final class StructuredEventLog {
    static let shared = StructuredEventLog()

    private let queue = DispatchQueue(label: "CarWithin.structured.events")
    private let session = UUID().uuidString
    private var events: [String] = []
    private var seq = 0
    private let maximum = 10_000
    private let fileURL: URL

    private init() {
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Diagnostics", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent("events-\(session).jsonl")
    }

    func record(_ name: String, _ fields: [String: Any] = [:]) {
        queue.async {
            self.seq += 1
            var object = fields
            object["event"] = name
            object["seq"] = self.seq
            object["session"] = self.session
            object["t"] = Date().timeIntervalSince1970
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
                  let text = String(data: data, encoding: .utf8) else { return }
            self.events.append(text)
            if self.events.count > self.maximum {
                self.events.removeFirst(self.events.count - self.maximum)
            }
            if self.seq % 50 == 0 { self.flushLocked() }
        }
    }

    func snapshotData() -> Data {
        queue.sync {
            flushLocked()
            return Data((events.joined(separator: "\n") + "\n").utf8)
        }
    }

    /// 失败时把最近事件另存一份，便于事后定位。
    func exportIncident(_ reason: String) {
        record("incident", ["reason": reason])
        let data = snapshotData()
        let directory = fileURL.deletingLastPathComponent()
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = directory.appendingPathComponent("incident-\(stamp).jsonl")
        try? data.write(to: url, options: .atomic)
    }

    private func flushLocked() {
        let text = events.joined(separator: "\n") + "\n"
        try? text.data(using: .utf8)?.write(to: fileURL, options: .atomic)
    }
}

extension Notification.Name {
    static let handlebarVolumeChanged = Notification.Name("CarWithin.handlebarVolumeChanged")
}

/// 车把音量键兼容模式：适用于把车把按键当成蓝牙音量变化的车型。
final class HandlebarVolumeSettingsController: UITableViewController {
    private let enabled = UISwitch()
    private let mappings: [(String, Int)] = [
        ("经典（上下 / 双击）", 0),
        ("Siri＋主页", 2)
    ]

    init() {
        super.init(style: .insetGrouped)
        title = CWL("车把音量键（实验）")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        enabled.isOn = UserDefaults.standard.bool(forKey: "handlebarVolumeEnabled")
        enabled.addTarget(self, action: #selector(toggleChanged), for: .valueChanged)
    }

    @objc private func toggleChanged() {
        UserDefaults.standard.set(enabled.isOn, forKey: "handlebarVolumeEnabled")
        NotificationCenter.default.post(name: .handlebarVolumeChanged, object: nil)
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? 1 : mappings.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 0 ? CWL("开关") : CWL("映射")
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        section == 0 ? CWL("只对把车把按键变成蓝牙音量变化的车型有效；AE6 Pro 用仪表按键透传，不需要开这个。默认关闭。") : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        if indexPath.section == 0 {
            cell.textLabel?.text = CWL("启用音量键兼容")
            cell.accessoryView = enabled
            cell.selectionStyle = .none
        } else {
            let item = mappings[indexPath.row]
            cell.textLabel?.text = item.0
            cell.accessoryType = UserDefaults.standard.integer(forKey: "handlebarVolumeMapping") == item.1 ? .checkmark : .none
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section == 1 else { return }
        UserDefaults.standard.set(mappings[indexPath.row].1, forKey: "handlebarVolumeMapping")
        tableView.reloadData()
        NotificationCenter.default.post(name: .handlebarVolumeChanged, object: nil)
    }
}

// MARK: - 快捷指令（App Intents，1.5.33）

extension Notification.Name {
    static let carWithinStartCasting = Notification.Name("CarWithin.startCasting")
    static let carWithinStopCasting = Notification.Name("CarWithin.stopCasting")
}

@available(iOS 16.0, *)
struct CarWithinStartCastingIntent: AppIntent {
    static var title: LocalizedStringResource = "开始投屏"
    static var description = IntentDescription("打开 CarWithin 并开始投屏。")
    static var openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(name: .carWithinStartCasting, object: nil)
        return .result()
    }
}

@available(iOS 16.0, *)
struct CarWithinStopCastingIntent: AppIntent {
    static var title: LocalizedStringResource = "停止投屏"
    static var description = IntentDescription("打开 CarWithin 并停止当前投屏。")
    static var openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(name: .carWithinStopCasting, object: nil)
        return .result()
    }
}

@available(iOS 16.0, *)
struct CarWithinShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: CarWithinStartCastingIntent(),
            phrases: ["用 \(.applicationName) 开始投屏"],
            shortTitle: "开始投屏",
            systemImageName: "play.circle.fill")
        AppShortcut(
            intent: CarWithinStopCastingIntent(),
            phrases: ["用 \(.applicationName) 停止投屏"],
            shortTitle: "停止投屏",
            systemImageName: "stop.circle.fill")
    }
}

// MARK: - 启动公告（1.5.37）

struct AnnouncementItem: Codable {
    var id: String
    var enabled: Bool
    var title: String
    var body: String
    var button: String?
    var minBuild: Int?
    var updatedAt: String?

    /// 1.5.84：随包内置公告——联网拉取失败/超时时的兜底，保证弹窗永远有正文。
    static var builtin: AnnouncementItem {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-"
        let body = """
        【功能指引】[一键诊断]
        • 顶部「一键诊断」：全面排查环境与投屏链路；
        • 右侧「故障诊断」：10 组组合全测（含旧协议），自动定位并上传诊断包；
        • 设置「实验区」：极核实验开关、遥测、车把音量键。

        —— v\(version) 内置公告 ——
        联网公告暂时拉取失败，先显示本内容；恢复联网后会自动替换为最新公告。
        """
        return AnnouncementItem(id: "builtin-\(version)", enabled: true,
                                title: "极核专用版 v\(version)（\(build)）", body: body,
                                button: nil, minBuild: nil, updatedAt: nil)
    }

    var buttonTitle: String { (button?.isEmpty == false) ? button! : CWL("知道了") }
}

enum AnnouncementService {
    static let endpoint = URL(string: "http://106.13.205.116:8787/announcement.json")!
    private static let cacheKey = "launchAnnouncementCache"

    static func cached() -> AnnouncementItem? {
        guard let cached = UserDefaults.standard.data(forKey: cacheKey) else { return nil }
        return try? JSONDecoder().decode(AnnouncementItem.self, from: cached)
    }

    static func fetch(completion: @escaping (AnnouncementItem?) -> Void) {
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: request) { data, _, _ in
            let installed = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0
            if let data, let item = try? JSONDecoder().decode(AnnouncementItem.self, from: data) {
                if let minBuild = item.minBuild, minBuild > installed {
                    completion(nil)
                    return
                }
                UserDefaults.standard.set(data, forKey: cacheKey)
                completion(item)
                return
            }
            if let cached = UserDefaults.standard.data(forKey: cacheKey),
               let item = try? JSONDecoder().decode(AnnouncementItem.self, from: cached) {
                completion(item)
            } else {
                completion(nil)
            }
        }.resume()
    }
}

final class FloatingTextViewController: UIViewController {
    private let heading: String
    private let bodyText: String
    private let buttonTitle: String
    private let compact: Bool
    private let caption: String?
    private let footerHint: String?
    /// 1.6.6：需要渲染成「通栏横条」的分段标题。
    private let sectionTitles: [String]
    private weak var captionLabelRef: UILabel?
    private weak var headingLabelRef: UILabel?
    private weak var bodyStackRef: UIStackView?

    init(title: String, caption: String? = nil, text: String, footer: String? = nil,
         button: String = CWL("知道了"), compact: Bool = false, highlight: [String] = []) {
        heading = title; bodyText = text; buttonTitle = button; self.compact = compact
        self.caption = caption
        self.footerHint = footer
        self.sectionTitles = highlight
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
    }

    /// 1.5.81：公告版本小字可在弹窗弹出后更新（版本检查异步返回）。
    func updateCaption(_ text: String) {
        captionLabelRef?.text = text
        captionLabelRef?.isHidden = false
    }

    /// 1.5.84：内置公告弹出后，联网公告到达时替换标题和正文。
    func updateContent(title: String, body: String) {
        headingLabelRef?.text = title
        rebuildBody(body)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - 正文：段落 + 通栏横条

    private func rebuildBody(_ text: String) {
        guard let stack = bodyStackRef else { return }
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var buffer: [String] = []

        func flush() {
            let joined = buffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            buffer.removeAll()
            guard !joined.isEmpty else { return }
            let label = UILabel()
            label.text = joined
            label.font = .systemFont(ofSize: 13.5)
            label.textColor = .label
            label.numberOfLines = 0
            stack.addArrangedSubview(label)
        }

        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if let bar = barTitle(for: line) {
                flush()
                stack.addArrangedSubview(makeSectionBar(bar))
            } else {
                buffer.append(raw)
            }
        }
        flush()
    }

    /// 哪些行要当横条：显式指定的标题，或「—— xxx ——」这种分隔行。
    private func barTitle(for line: String) -> String? {
        guard !line.isEmpty else { return nil }
        if sectionTitles.contains(line) { return line }
        if line.hasPrefix("——") && line.hasSuffix("——") {
            var text = line
            text.removeFirst(2)
            text.removeLast(2)
            return text.trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// 通栏横条：白底、圆角、左内边距 10、左右与正文对齐。
    private func makeSectionBar(_ title: String) -> UIView {
        let pill = UIView()
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.backgroundColor = .systemBackground
        pill.layer.cornerRadius = 8
        pill.layer.cornerCurve = .continuous

        let label = UILabel()
        label.text = title
        label.font = .systemFont(ofSize: 11.5, weight: .bold)
        label.textColor = .secondaryLabel
        label.numberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(lessThanOrEqualTo: pill.trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: pill.topAnchor, constant: 6),
            label.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -6)
        ])

        let row = UIView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(pill)
        NSLayoutConstraint.activate([
            pill.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            pill.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            pill.topAnchor.constraint(equalTo: row.topAnchor),
            pill.bottomAnchor.constraint(equalTo: row.bottomAnchor)
        ])
        return row
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        let dim = UIView()
        dim.backgroundColor = UIColor.black.withAlphaComponent(0.28)
        dim.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(dim)
        NSLayoutConstraint.activate([
            dim.topAnchor.constraint(equalTo: view.topAnchor),
            dim.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            dim.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            dim.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        // 1.6.6：统一骨架——标题双行 / 中部滚动 / 底部提示 + 按钮。
        let contentHost = UIView()
        contentHost.backgroundColor = .secondarySystemBackground
        contentHost.clipsToBounds = true

        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.showsVerticalScrollIndicator = false
        contentHost.addSubview(scroll)

        let body = UIStackView()
        body.axis = .vertical
        body.spacing = 9
        body.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(body)
        bodyStackRef = body

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: contentHost.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: -16),
            scroll.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
            body.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 10),
            body.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            body.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -10),
            body.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor)
        ])

        let captionLabel = UILabel()
        captionLabel.text = caption ?? ""
        captionLabel.font = .systemFont(ofSize: 10)
        captionLabel.textColor = .secondaryLabel
        captionLabelRef = captionLabel

        let titleLabel = UILabel()
        titleLabel.text = heading
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.numberOfLines = 1
        headingLabelRef = titleLabel

        let hintLabel = UILabel()
        hintLabel.text = footerHint ?? ""
        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.textColor = .secondaryLabel
        hintLabel.numberOfLines = 0

        let button = UIButton(type: .system)
        button.setTitle(buttonTitle, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 13.5, weight: .semibold)
        button.setTitleColor(.white, for: .normal)
        button.backgroundColor = .systemBlue
        button.layer.cornerRadius = 10
        button.layer.cornerCurve = .continuous
        button.heightAnchor.constraint(equalToConstant: 36).isActive = true
        button.addTarget(self, action: #selector(closePanel), for: .touchUpInside)

        var footer: [UIView] = [button]
        if footerHint?.isEmpty == false { footer.insert(hintLabel, at: 0) }

        buildDialogCard(in: view, titleView: titleLabel, title: heading,
                        subtitleView: (caption?.isEmpty == false) ? captionLabel : nil,
                        contentHost: contentHost, footerViews: footer,
                        closeAction: #selector(closePanel), closeTarget: self)

        rebuildBody(bodyText)
        _ = ScrollThumbView(scrollView: scroll)

        // 1.6.4：点弹窗外面的暗色区域关闭弹窗。
        let tap = UITapGestureRecognizer(target: self, action: #selector(backgroundTapped(_:)))
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
    }

    /// 1.6.4：只有点到卡片外面才关闭。
    @objc private func backgroundTapped(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: view)
        guard let card = cardForHitTest(point) else { dismiss(animated: true); return }
        if !card.frame.contains(point) { dismiss(animated: true) }
    }

    private func cardForHitTest(_ point: CGPoint) -> UIView? {
        for sub in view.subviews.reversed() where sub.layer.cornerRadius == 22 {
            if sub.frame.contains(point) { return sub }
        }
        return nil
    }

    @objc private func closePanel() {
        dismiss(animated: true)
    }
}

// MARK: - 一键诊断（1.5.37）

extension ReceiverViewController {
    func presentOneClickDiagnosis() {
        present(OneClickDiagnosisViewController(owner: self), animated: true)
    }

    var diagnosticHasVideo: Bool { displayedVideo }
    var diagnosticFPS: Double { currentZeehoFPS ?? 0 }
    var diagnosticModelName: String {
        // 1.6.7：选了「其他极核（自适应）」时名字是空串，报告里要写清，别留空白。
        if let name = zeehoDisplayModel {
            return name.isEmpty ? CWL("其他极核") : name
        }
        return recognizedZeehoModel ?? CWL("未选择")
    }
    /// 车机当前是否真的显示着诊断页；nil 表示还没收到首帧回调。
    var diagnosticInstrumentShowsPage: Bool? { diagnosticInstrumentShowingPage }
    /// 只有「极核全系自适应」才把协议组合检测并进诊断。
    var diagnosticComboAvailable: Bool { outputMode == .zeehoAdaptive }
    var diagnosticComboResults: [ZeehoComboTestResult] { zeehoTestResults }
    var diagnosticComboGroupIndex: Int? { zeehoTestGroupIndex }
    var diagnosticComboRoundIndex: Int { zeehoTestRound }
    var diagnosticRunning: Bool { running }
    var diagnosticMeterNameNow: String? { meterName }
    var diagnosticMeterSizeTextNow: String? { meterSizeText }
    /// 201：这次 CarPlay 走到哪一步（0 没连上 / 1 控制连接 / 2 配对通过 / 3 开始播放）。
    var diagnosticCarPlayStage: Int { diagnosticCarPlayStageValue }
    /// 1.6.11：这次 CarPlay 是否真的收到了视频画面请求（与“开始播放”分开记录）。
    var diagnosticCarPlayVideoRequested: Bool { diagnosticCarPlayVideoRequestedValue }
    var diagnosticUsesAutomaticAddress: Bool { usesAutomaticZeehoAddress }
    var diagnosticTargetText: String {
        usesAutomaticZeehoAddress ? "" : (activeZeehoAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var diagnosticIsAE8: Bool {
        outputMode == .zeehoAE8
            || (zeehoDisplayModel?.contains("AE8") == true)
            || (recognizedZeehoModel?.contains("AE8") == true)
            || effectiveZeehoPreset?.width == 1280
    }
    var diagnosticHasMFi: Bool { identity != nil }
    var diagnosticCodecError: Bool { diagnosticCodecErrorSeen }
    var diagnosticCarPlayControlConnected: Bool { outputConnected }
    var diagnosticAudioRouteText: String {
        AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName ?? "-"
    }

    /// 200：把这次稳定性检测的实测结果整理成「推荐设置」（只给能真正写进设置的项目）。
    func diagnosticRecommendedSettings(meterSizeText: String?, appliedSize: InstrumentFrameSize?,
                                       measuredFPS: Double,
                                       stepStates: [String: DiagnosisStepState]) -> DiagnosisRecommendedSettings {
        let reported = meterSizeText
            .flatMap { Self.parseFrameSize($0) }
            .flatMap { Self.isPlausibleReportedSize($0) ? $0 : nil }
        let size = reported ?? appliedSize
        let sizeText = size.map { $0.description + (reported == nil ? CWL("（本次使用）") : CWL("（仪表上报）")) }

        var connection: DiagnosisRecommendedSettings.Connection?
        if diagnosticIsAE8 {
            let defaults = UserDefaults.standard
            // 10711 没回话就保留/打开备用通道；尺寸口径与扩展能力这轮没有单独试，保持现状。
            let currentFallback = (defaults.object(forKey: "ae8FallbackChannel") as? Bool) ?? true
            connection = .init(fallbackChannel: stepStates["14"] == .warn ? true : currentFallback,
                               phoneScreen: defaults.bool(forKey: "zeehoExpPhoneScreenDisplay"),
                               noSupportExtension: defaults.bool(forKey: "zeehoExpNoSupportFunctionEx"))
        }

        let frameRate = measuredFPS > 0 ? Self.recommendedFrameRate(for: measuredFPS) : nil
        let bitrate = size.flatMap { current in
            frameRate.map { Self.recommendedTestBitrate(size: current, frameRate: $0) }
        }
        let keysText: String?
        switch stepStates["keylisten"] {
        case .some(.ok): keysText = CWL("已收到按键帧")
        case .some(.warn), .some(.fail): keysText = CWL("未收到按键帧（不影响投屏）")
        default: keysText = nil
        }
        return DiagnosisRecommendedSettings(model: diagnosticModelName, size: size, sizeText: sizeText,
                                            connection: connection, frameRate: frameRate, bitrate: bitrate,
                                            keysText: keysText)
    }

    /// 200：「一键采用」——真的写进设置，再刷新设置页和状态栏。
    @discardableResult
    func diagnosticApplyRecommendedSettings(_ settings: DiagnosisRecommendedSettings) -> String {
        let defaults = UserDefaults.standard
        var parts: [String] = []
        if let size = settings.size {
            defaults.set("\(size.width)x\(size.height)", forKey: "lastTestedSize")
            rememberSizeForCurrentHUName(size)
            // 固定车型档要按「跟随仪表上报尺寸」才会采用记忆尺寸；用户手动关过才需要打开。
            if !(defaults.object(forKey: "zeehoFollowReportedSize") as? Bool ?? true) {
                defaults.set(true, forKey: "zeehoFollowReportedSize")
                followReportedSizeSwitch.isOn = true
                parts.append(CWL("打开「跟随仪表上报尺寸」"))
            }
            parts.append(size.description)
        }
        if let rate = settings.frameRate {
            defaults.set(rate.rawValue, forKey: "zeehoAE4iFrameRate")
            defaults.set(rate.rawValue, forKey: "zeehoSEPlusFrameRate")
            if let index = ZeehoFrameRate.allCases.firstIndex(of: rate) {
                zeehoAE4iFrameRateControl.selectedSegmentIndex = index
                zeehoSEPlusFrameRateControl.selectedSegmentIndex = index
            }
            parts.append(rate.title)
        }
        if let bitrate = settings.bitrate {
            defaults.set(bitrate.rawValue, forKey: "zeehoAE4iBitrate")
            defaults.set(bitrate.rawValue, forKey: "zeehoSEPlusBitrate")
            if let index = ZeehoBitrate.allCases.firstIndex(of: bitrate) {
                zeehoAE4iBitrateControl.selectedSegmentIndex = index
                zeehoSEPlusBitrateControl.selectedSegmentIndex = index
            }
            parts.append(CWL("码率 ") + bitrate.title)
        }
        if let connection = settings.connection {
            defaults.set(connection.fallbackChannel, forKey: "ae8FallbackChannel")
            defaults.set(connection.phoneScreen, forKey: "zeehoExpPhoneScreenDisplay")
            defaults.set(connection.noSupportExtension, forKey: "zeehoExpNoSupportFunctionEx")
            ae8FallbackSwitch.isOn = connection.fallbackChannel
            zeehoExpPhoneScreenSwitch.isOn = connection.phoneScreen
            zeehoExpNoExSwitch.isOn = connection.noSupportExtension
            parts.append(connection.text)
        }
        let summary = parts.joined(separator: " · ")
        let text = summary.isEmpty ? CWL("已应用推荐设置") : CWL("已应用推荐设置：") + summary
        log(text)
        statusLabel.text = text
        updateZeehoStatus(text)
        reloadVisibleSettings()
        return summary
    }

    func diagnosticSetModel(_ name: String) {
        zeehoDisplayModel = name
        zeehoStartMode = .adaptive
    }

    @discardableResult
    func diagnosticStartCasting(keepPage: Bool = false, testPattern: Bool = false) -> Bool {
        guard !running else {
            log(CWL("[TEST] start 失败：running 仍为 true（stop 未退干净）"))
            return false
        }
        diagnosticSessionActive = true
        if !keepPage {
            diagnosticPageSnapshot = nil
            diagnosticInstrumentShowingPage = nil
        }
        diagnosticRunStartAt = Date()
        diagnosticCarPlayFirstAt = nil
        // 201：每次重新请求 CarPlay 都从零开始记断点。
        diagnosticCarPlayStageValue = 0
        diagnosticCarPlayVideoRequestedValue = false
        diagnosticStreamingAt = nil
        diagnosticBlackFrames = 0
        diagnosticFirstFrameSentAt = nil
        diagnosticCodecErrorSeen = false
        diagnosticCodecErrorCount = 0
        diagnosticCapabilitySeen = false
        diagnosticConfigSeen = false
        currentZeehoFPS = nil
        currentZeehoBitrateBps = nil
        toggleReceiverImpl(testPatternOverride: testPattern ? true : nil)
        return true
    }

    /// 诊断第 17 步：stop 会清 testPatternMode，所以用显式 override 强制测试图；
    /// 停止时不发「停止投屏」通知，仪表停留在上一帧，不露原界面。
    @discardableResult
    func diagnosticStartTestPattern() -> Bool {
        diagnosticSuppressAutoStart = true
        diagnosticSilentStop(true)
        diagnosticCancelStrayStarts()
        log(CWL("[TEST] 测试图启动（override）"))
        defer {
            diagnosticSilentStop(false)
            diagnosticSuppressAutoStart = false
        }
        if running { stop() }
        return diagnosticStartCasting(testPattern: true)
    }

    /// 诊断中途重启会话：重启窗口内禁止自动启动，停止时不通知仪表（不露原界面），页面可选保留。
    /// 1.6.7：等上一次真正停稳（running=false，最多 3 秒）再启动，不在 stop 当场抢跑。
    func diagnosticRestartCasting(keepPage: Bool) {
        diagnosticSuppressAutoStart = true
        diagnosticSilentStop(true)
        diagnosticCancelStrayStarts()
        let start: () -> Void = { [weak self] in
            guard let self else { return }
            self.diagnosticStartCasting(keepPage: keepPage)
            self.diagnosticSilentStop(false)
            self.diagnosticSuppressAutoStart = false
        }
        if running {
            diagnosticStopCastingAndWait(start)
        } else {
            start()
        }
    }

    /// 诊断切换窗口内，取消可能抢跑的正常启动路径（网络地址监视/自动重连）。
    func diagnosticCancelStrayStarts() {
        networkStartupTask?.cancel()
        networkStartupTask = nil
        autoReconnectSettleTask?.cancel()
        autoReconnectSettleTask = nil
    }

    func diagnosticHoldAutoStart(_ hold: Bool) {
        diagnosticSuppressAutoStart = hold
    }

    /// 静默停止：不发「停止投屏」通知，仪表停留在上一帧，换组/换模式不露原界面。
    func diagnosticSilentStop(_ silent: Bool) {
        TailingConnection.suppressStopNotify = silent
        Zeeho62Legacy.suppressStopNotify = silent
        if silent { log(CWL("[SILENT] 静默停止（不通知仪表）")) }
    }

    func diagnosticStopCasting() {
        diagnosticSessionActive = false
        diagnosticComboRunning = false
        diagnosticPageSnapshot = nil
        diagnosticInstrumentShowingPage = nil
        diagnosticRunStartAt = nil
        diagnosticCarPlayFirstAt = nil
        diagnosticStreamingAt = nil
        diagnosticFirstFrameSentAt = nil
        diagnosticCodecErrorSeen = false
        diagnosticCodecErrorCount = 0
        receiver.setDiagnosticPage(nil)
        if running { toggleReceiver() }
    }

    /// 1.5.89：停止投屏并等它真正停完（running=false）再回调——端口探测/重连前用，避免自己占自己。
    func diagnosticStopCastingAndWait(_ completion: @escaping () -> Void) {
        let wasRunning = running
        diagnosticStopCasting()
        guard wasRunning else { completion(); return }
        var tries = 0
        func poll() {
            tries += 1
            if !running || tries >= 24 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: completion)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: poll)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: poll)
    }

    /// 1.6.8：诊断第一帧阶梯的第三级——不再"缩一档"，直接把源画布换成 800×480
    /// （作者实车验证：AE8 选 5/5.5 寸的 800×480 能正常出画）。等投屏真正停稳再重连。
    /// 成功回调新尺寸；已经就是 800×480 或重连失败回调 nil。
    func diagnosticDowngradeSource(completion: @escaping (InstrumentFrameSize?) -> Void) {
        let target = InstrumentFrameSize(width: 800, height: 480)
        let current = zeehoSourcePreset ?? zeehoAdaptiveSourceSize
        if let current, current == target {
            log(CWL("[DOWN] 当前已是 800×480，无法再换尺寸"))
            completion(nil)
            return
        }
        diagnosticSourceBeforeDowngrade = current ?? target
        zeehoAdaptiveSourceSize = target
        zeehoForcedSourceSize = target
        zeehoStartMode = .adaptive
        diagnosticSuppressAutoStart = true
        log(CWL("[DOWN] 换尺寸 ") + (current?.description ?? CWL("未知")) + " → " + target.description + CWL("，等投屏停稳后重连"))
        StructuredEventLog.shared.record("diag.downgrade", ["from": current?.description ?? "unknown", "to": target.description])
        let began = Date()
        diagnosticStopCastingAndWait { [weak self] in
            guard let self else { completion(nil); return }
            self.diagnosticSuppressAutoStart = false
            self.diagnosticDowngradeAt = Date()
            let started = self.diagnosticStartCasting(keepPage: true)
            let elapsed = Date().timeIntervalSince(began)
            StructuredEventLog.shared.record("diag.downgrade.restart", [
                "ok": started, "elapsed": elapsed, "size": target.description
            ])
            self.log(CWL("[DOWN] 重连") + (started ? CWL("已发起") : CWL("失败")) +
                     "（" + String(format: "%.1f", elapsed) + CWL(" 秒）"))
            completion(started ? target : nil)
        }
    }

    // MARK: - 1.6.2 故障诊断阶段 B 探测

    /// 当前会话的源画布尺寸（探测降档时以它为基准）。
    var diagnosticCurrentSourceSize: InstrumentFrameSize? { zeehoSourcePreset ?? zeehoAdaptiveSourceSize }

    /// 当前实测码率（Mbit/s），写报告用。
    var diagnosticBitrateMbps: Double { Double(currentZeehoBitrateBps ?? 0) / 1_000_000.0 }

    /// 设置/还原探测用的画布尺寸；诊断结束必须传 nil 还原。
    func diagnosticSetProbeSize(_ size: InstrumentFrameSize?, base: InstrumentFrameSize) {
        diagnosticProbeSize = size
        if let size {
            zeehoForcedSourceSize = size
            zeehoAdaptiveSourceSize = size
        } else {
            zeehoForcedSourceSize = nil
            zeehoAdaptiveSourceSize = base
        }
        log(CWL("[PROBE] 画布 ") + (size?.description ?? base.description))
    }

    /// 清掉所有探测开关（阶段 B 结束/中断时调用）。
    func diagnosticClearProbe() {
        diagnosticProbeFrameRate = nil
        diagnosticProbeJPEG = false
        diagnosticProbeSize = nil
        zeehoForcedSourceSize = nil
    }

    /// 1.6.1：诊断结束时还原降档前的尺寸，下次正常投屏仍按原画质。
    func diagnosticRestoreSourceSize() {
        guard let original = diagnosticSourceBeforeDowngrade else {
            zeehoForcedSourceSize = nil
            return
        }
        diagnosticSourceBeforeDowngrade = nil
        diagnosticDowngradeAt = nil
        zeehoForcedSourceSize = nil
        zeehoAdaptiveSourceSize = original
        log(CWL("[DOWN] 还原画布 ") + original.description)
        StructuredEventLog.shared.record("diag.downgrade.restore", ["size": original.description])
    }

    /// 1.6.1：降档后这一步的实测数据，拼进报告正文回传。
    var diagnosticDowngradeSummary: String {
        guard diagnosticSourceBeforeDowngrade != nil else { return "" }
        let fps = String(format: "%.1f", diagnosticFPS)
        let mbit = String(format: "%.1f", Double(currentZeehoBitrateBps ?? 0) / 1_000_000.0)
        return CWL("降档后 ") + "\(fps) FPS / \(mbit) Mbit/s / " + CWL("黑帧 ") + "\(diagnosticBlackFrames)"
    }

    /// 手机面板更新车机黑底页；传 nil 表示切回 CarPlay。
    func diagnosticUpdatePage(_ page: ZeehoDiagnosticPage?) {
        diagnosticPageSnapshot = page
        receiver.setDiagnosticPage(page)
    }

    /// 诊断中的组合检测：沿用原来的 3 组 × 3 轮引擎，只把入口从首页测试按钮挪到诊断面板。
    func diagnosticStartComboSweep() {
        guard !running, !waitingForNetwork, identity != nil,
              outputMode.zeehoProfile != nil,
              modeControl.selectedSegmentIndex == 1 else {
            onDiagnosticComboFailed?(CWL("组合检测无法开始：需要本机 CarPlay 模式与 MFi 身份"))
            return
        }
        diagnosticComboRunning = true
        beginZeehoComboTest()
        if !zeehoTestRunning {
            diagnosticComboRunning = false
            onDiagnosticComboFailed?(CWL("组合检测未能启动"))
        }
    }

    func diagnosticCancelComboSweep() {
        guard diagnosticComboRunning else { return }
        diagnosticComboRunning = false
        cancelZeehoComboTest()
    }

    func diagnosticUpload(_ report: String) {
        // 同一份报告 60 秒内只传一次，避免连点/重试造成重复包。
        if diagnosticLastReport == report, let last = diagnosticLastUploadAt,
           Date().timeIntervalSince(last) < 60 {
            log(CWL("[DIAG] 重复诊断报告，60 秒内已上传，跳过"))
            return
        }
        diagnosticLastReport = report
        diagnosticLastUploadAt = Date()
        StructuredEventLog.shared.record("diagnosis.result", ["report": report])
        log("[DIAG] " + report.replacingOccurrences(of: "\n", with: " | "))
        performDiagnosticUpload(model: diagnosticUploadLabel, issue: report, force: true)
    }
}


final class DiagnosisGuideViewController: UIViewController {
    private let steps: [DiagnosisStepDef]
    private let dim = UIView()
    private let card = UIView()
    private let scrollView = UIScrollView()
    private let stack = UIStackView()

    init(steps: [DiagnosisStepDef]) {
        self.steps = steps
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        dim.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        dim.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(dim)

        // 1.6.6：卡片由统一骨架创建（buildDialogCard）。
        let subtitle = UILabel()
        subtitle.text = CWL("根据检测结果查找对应解决办法。")
        subtitle.font = .systemFont(ofSize: 10)
        subtitle.textColor = .secondaryLabel

        stack.axis = .vertical
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)
        scrollView.showsVerticalScrollIndicator = false
        scrollView.setContentHuggingPriority(.defaultLow, for: .vertical)

        var lastPhase = ""
        for (index, def) in steps.enumerated() {
            if def.phase != lastPhase {
                lastPhase = def.phase
                // 1.6.4：大类也做成圆角小标签（与诊断面板一致）。
                let pill = makePhasePill(def.phase)
                let row = UIView()
                row.translatesAutoresizingMaskIntoConstraints = false
                row.addSubview(pill)
                NSLayoutConstraint.activate([
                    pill.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                    pill.topAnchor.constraint(equalTo: row.topAnchor),
                    pill.bottomAnchor.constraint(equalTo: row.bottomAnchor),
                    pill.trailingAnchor.constraint(equalTo: row.trailingAnchor)
                ])
                stack.addArrangedSubview(row)
                stack.setCustomSpacing(8, after: row)
            }
            let name = UILabel()
            name.text = "\(index + 1)  \(def.title)"
            name.font = .systemFont(ofSize: 12.5, weight: .semibold)
            name.numberOfLines = 0
            stack.addArrangedSubview(name)
            stack.setCustomSpacing(2, after: name)

            let failure = UILabel()
            failure.text = CWL("失败：") + def.failure
            failure.font = .systemFont(ofSize: 11.5)
            failure.textColor = .systemOrange
            failure.numberOfLines = 0
            stack.addArrangedSubview(failure)

            let fix = UILabel()
            fix.text = CWL("解决：") + def.fix
            fix.font = .systemFont(ofSize: 11.5)
            fix.textColor = .systemTeal
            fix.numberOfLines = 0
            stack.addArrangedSubview(fix)
            stack.setCustomSpacing(9, after: fix)
        }

        let confirm = UIButton(type: .system)
        confirm.setTitle(CWL("确定"), for: .normal)
        confirm.titleLabel?.font = .systemFont(ofSize: 13.5, weight: .semibold)
        confirm.backgroundColor = .systemBlue
        confirm.setTitleColor(.white, for: .normal)
        confirm.layer.cornerRadius = 10
        confirm.heightAnchor.constraint(equalToConstant: 36).isActive = true
        confirm.addTarget(self, action: #selector(closePanel), for: .touchUpInside)

        let scrollHost = UIView()
        scrollHost.backgroundColor = .secondarySystemBackground
        scrollHost.translatesAutoresizingMaskIntoConstraints = false
        scrollHost.addSubview(scrollView)
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.showsVerticalScrollIndicator = false

        NSLayoutConstraint.activate([
            dim.topAnchor.constraint(equalTo: view.topAnchor),
            dim.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            dim.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            dim.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        buildDialogCard(in: view, title: CWL("排查指南"), subtitleView: subtitle,
                        contentHost: scrollHost, footerViews: [confirm],
                        closeAction: #selector(closePanel), closeTarget: self)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: scrollHost.topAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: scrollHost.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: scrollHost.trailingAnchor, constant: -10),
            scrollView.bottomAnchor.constraint(equalTo: scrollHost.bottomAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            stack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -32)
        ])
        _ = ScrollThumbView(scrollView: scrollView)
    }

    @objc private func closePanel() {
        dismiss(animated: true)
    }
}
