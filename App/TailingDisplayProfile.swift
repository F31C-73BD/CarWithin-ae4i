import Foundation
import CoreGraphics

enum ZeehoFrameRate: Int, CaseIterable, Sendable {
    case fps25 = 25
    case fps30 = 30
    /// 1.5.68：40 档（部分仪表在 30/45 之间更稳）。
    case fps40 = 40
    /// 贴着仪表拉帧上限跑的两档：波动比「目标 60、实际 40–55」更均匀。
    case fps45 = 45
    case fps50 = 50
    case fps60 = 60

    var title: String { self == .fps60 ? "60 FPS（实验）" : "\(rawValue) FPS" }
    var sourceFPS: Int { max(30, rawValue) }
    var bitrate: Int { 2_500_000 * rawValue / 25 }
}

enum ZeehoVideoMode: Int, CaseIterable, Sendable {
    case transcode = 0, relay = 1
    var title: String { self == .relay ? "H.264 直传（实验）" : "兼容转码" }
    func effective(for rate: ZeehoFrameRate) -> Self {
        // A compressed P-frame cannot be discarded to turn a 30 FPS source into 25 FPS.
        rate == .fps25 ? .transcode : self
    }
}

enum ZeehoCanvas: Int, CaseIterable, Sendable {
    case wide = 0, compatible = 1
    var title: String { self == .wide ? "全宽 1600×770" : "兼容 800×480" }
    var size: InstrumentFrameSize {
        self == .wide ? InstrumentFrameSize(width: 1600, height: 770) : InstrumentFrameSize(width: 800, height: 480)
    }
}

/// 仪表输出的编码码率。自动档按 profile 的像素倍率从 2.5 Mbit/s 起算并随帧率放大；
/// 手动档直接给定值。码率越高越清晰，也越吃仪表 Wi-Fi 和解码能力。
enum ZeehoBitrate: Int, CaseIterable, Sendable {
    case auto = 0, m12 = 12, m15 = 15, m18 = 18, m24 = 24, m30 = 30

    var title: String { self == .auto ? CWL("自动（推荐）") : "\(rawValue)M" }
    var bitsPerSecond: Int? { self == .auto ? nil : rawValue * 1_000_000 }
}

/// H.264 编码档位。Main 允许 CABAC，同码率下文字更干净；极个别老解码器只认 Baseline。
enum ZeehoEncodeProfile: Int, CaseIterable, Sendable {
    case baseline = 0, main = 1

    var title: String { self == .baseline ? CWL("兼容") : CWL("清晰") }
}

/// A bounded compressed-frame FIFO. On overflow, discard the dependent GOP and wait for IDR.
/// The owner supplies synchronization and SPS/PPS with every keyframe.
struct ZeehoRelayBuffer {
    private var frames: [Data] = []
    private var bytes = 0
    private(set) var waitingForKeyframe = true
    private(set) var discardedGroups = 0
    let maximumFrames: Int
    let maximumBytes: Int

    init(maximumFrames: Int = 30, maximumBytes: Int = 8 * 1024 * 1024) {
        precondition(maximumFrames > 0 && maximumBytes > 0)
        self.maximumFrames = maximumFrames
        self.maximumBytes = maximumBytes
    }

    mutating func reset() {
        frames.removeAll(keepingCapacity: true)
        bytes = 0
        waitingForKeyframe = true
    }

    /// True means that a new keyframe is required. Never retain a dependent tail after overflow.
    mutating func append(_ data: Data, keyframe: Bool) -> Bool {
        if data.count > maximumBytes {
            reset(); discardedGroups += 1
            return true
        }
        if frames.count >= maximumFrames || bytes + data.count > maximumBytes {
            reset(); discardedGroups += 1
        }
        guard !waitingForKeyframe || keyframe else { return true }
        waitingForKeyframe = false
        frames.append(data); bytes += data.count
        return false
    }

    mutating func pop() -> Data? {
        guard !frames.isEmpty else { return nil }
        let result = frames.removeFirst()
        bytes -= result.count
        return result
    }
}

struct InstrumentFrameSize: Equatable, Sendable, CustomStringConvertible {
    let width: Int
    let height: Int

    var description: String { "\(width)×\(height)" }

    /// 1.6.1：降一档尺寸——宽高各缩到四分之三（默认），取偶数，最小宽 640。
    /// 已经到最小宽度时返回 nil（表示无法再降）。
    func lowered(factor: Double = 0.75, minimumWidth: Int = 640) -> InstrumentFrameSize? {
        let evenWidth = Int((Double(width) * factor / 2).rounded()) * 2
        let evenHeight = Int((Double(height) * factor / 2).rounded()) * 2
        let newWidth = max(minimumWidth, evenWidth)
        guard newWidth < width else { return nil }
        return InstrumentFrameSize(width: newWidth, height: max(240, evenHeight))
    }

    func fittedRect(for source: CGSize) -> CGRect {
        let canvasWidth = CGFloat(width), canvasHeight = CGFloat(height)
        let scale = min(canvasWidth / source.width, canvasHeight / source.height)
        let w = source.width * scale, h = source.height * scale
        return CGRect(x: (canvasWidth - w) / 2, y: (canvasHeight - h) / 2, width: w, height: h)
    }
}

enum TailingDisplayProfile: Equatable, Sendable {
    case tailing43
    case zeeho62
    case zeehoSEPlus
    case zeehoAE2
    /// 2026 款极核 AE4i Pro+ 这类新一代 6.2 寸仪表：面板像素 2048×968
    /// （1024×484 的 2 倍），媒体配置阶段就上报这个尺寸。
    case zeehoAE4i
    /// 极核 AE5i/AE5i Pro 6.2 寸：媒体协商上报 1024×600，CarPlay 源画布用
    /// 1024×484（避开上下各约 58 px 的系统栏），再居中输出到 1024×600。
    case zeehoAE5i
    /// 极核 AE3/AE3i 5 寸：媒体协商上报 1600×770，按该尺寸原样编码。
    case zeehoAE3
    /// 极核 AE4 MAX（2025 款）6.2 寸：上报 1024×600，走新协议栈。
    case zeehoAE4Max25
    /// 极核 AE8 MY25：这一代仪表不回尺寸时，按 5/5.5 寸的 800×480 起播（作者实车验证）。
    case zeehoAE8
    /// 极核 AE4 Pro（2025）：面板 1024×488，但仪表常常不回尺寸，按 800×480 起播兜底。
    case zeehoAE4Pro

    var isZeeho: Bool { self != .tailing43 }

    /// CarPlay starts producing frames before the instrument reports its media dimensions.
    var preferredSize: InstrumentFrameSize {
        switch self {
        case .tailing43: return InstrumentFrameSize(width: 480, height: 272)
        case .zeeho62, .zeehoAE2: return InstrumentFrameSize(width: 1024, height: 480)
        case .zeehoSEPlus: return InstrumentFrameSize(width: 800, height: 480)
        // 按面板像素向 CarPlay 请求画面，缩放时才能一比一，不白白放大 2 倍。
        case .zeehoAE4i: return InstrumentFrameSize(width: 2048, height: 968)
        case .zeehoAE5i: return InstrumentFrameSize(width: 1024, height: 484)
        case .zeehoAE3: return InstrumentFrameSize(width: 1600, height: 770)
        case .zeehoAE4Max25: return InstrumentFrameSize(width: 1024, height: 600)
        // 1.6.8：AE8 不再写死 1280×676。仪表不回尺寸时按作者验证过的 800×480 起播，
        // 仪表回了尺寸就以它为准（见 outputSize）。
        case .zeehoAE8: return InstrumentFrameSize(width: 800, height: 480)
        // 1.6.8：AE4 Pro 不再借 AE4i 的 2048×968，没尺寸时按 800×480 起播。
        case .zeehoAE4Pro: return InstrumentFrameSize(width: 800, height: 480)
        }
    }

    /// 仪表实际解码面板；除 AE5i/AE5i Pro 外与 CarPlay 源画布相同。
    var panelSize: InstrumentFrameSize {
        switch self {
        case .zeehoAE5i: return InstrumentFrameSize(width: 1024, height: 600)
        default: return preferredSize
        }
    }

    /// 编码码率随仪表输出像素数放大。旧款 6.2 寸 1024×480 用 2.5 Mbit/s 实测可用，
    /// 2048×968 的像素数是它的 4 倍；再留一点余量给文字边缘，取 6 倍。
    var bitrateScale: Double {
        switch self {
        case .zeehoAE4i: return 6
        case .zeehoAE5i: return 1.5
        case .zeehoAE3: return 2.5
        case .zeehoAE4Max25: return 3
        default: return 1
        }
    }

    /// 2 倍屏上的文字边缘对量化很敏感，编码时优先画质而不是编码速度。
    var prioritizesEncodingQuality: Bool { self == .zeehoAE4i || self == .zeehoAE4Max25 || self == .zeehoAE3 }

    func outputSize(for reported: InstrumentFrameSize) -> InstrumentFrameSize? {
        switch self {
        case .tailing43:
            return reported == preferredSize ? preferredSize : nil
        case .zeeho62:
            // 极核一代屏（自适应）：接受仪表上报尺寸（偶数、横向），按上报原样编码。
            // AE3 Pro（1600×770）等旧协议设备也能走这一档，不再死绑 1024×480/484/488。
            guard (480...2048).contains(reported.width), (272...1080).contains(reported.height),
                  reported.width >= reported.height, reported.width.isMultiple(of: 2),
                  reported.height.isMultiple(of: 2) else { return nil }
            return reported
        case .zeehoAE2:
            guard (240...1920).contains(reported.width), (240...1080).contains(reported.height) else { return nil }
            return InstrumentFrameSize(width: reported.width & ~1, height: reported.height & ~1)
        case .zeehoSEPlus:
            // Use the PXC media dimensions verbatim. Bound pixel-buffer allocations and
            // require even dimensions for the encoder's 4:2:0 chroma format.
            guard (2...1920).contains(reported.width), (2...1080).contains(reported.height),
                  reported.width >= reported.height, reported.width.isMultiple(of: 2),
                  reported.height.isMultiple(of: 2) else { return nil }
            return reported
        case .zeehoAE4i, .zeehoAE4Max25, .zeehoAE3:
            // 仪表上报的多半就是它自己解码缓冲区的尺寸：2048×968 是 1024×484 面板的
            // 2 倍上报。按上报尺寸原样编码，仪表放大或一比一都正确；老款 1024×480 的
            // 6.2 寸仪表选到这一项时也接受，编码时再缩到它的尺寸。
            guard (1024...2048).contains(reported.width), (480...1080).contains(reported.height),
                  reported.width >= reported.height, reported.width.isMultiple(of: 2),
                  reported.height.isMultiple(of: 2) else { return nil }
            return reported
        case .zeehoAE8, .zeehoAE4Pro:
            // 1.6.8：上报即用。仪表说多少就编码多少，只挡明显不合理的值。
            // 高度是奇数时向上补成偶数（H.264 4:2:0 要求），面板实际高度不变。
            guard (480...2048).contains(reported.width), (272...1080).contains(reported.height),
                  reported.width >= reported.height else { return nil }
            return InstrumentFrameSize(width: reported.width - reported.width % 2,
                                       height: reported.height + reported.height % 2)
        case .zeehoAE5i:
            // AE5i/AE5i Pro 原厂可视区可能报 480/488；仪表解码面板固定 1024×600。
            // CarPlay 源画布由 preferredSize 固定为 1024×484，居中补黑后再输出。
            guard (800...2048).contains(reported.width), (480...1080).contains(reported.height),
                  reported.width >= reported.height else { return nil }
            return InstrumentFrameSize(width: 1024, height: 600)
        }
    }
}

/// 极核「全系自适应」要依次尝试的协议组合。顺序即优先级。
enum ZeehoAdaptiveCombo: Int, CaseIterable, Sendable {
    /// 新协议栈 + H.264。
    case newH264 = 0
    /// 新协议栈 + JPEG 握手。
    case newJPEG = 1
    /// 旧协议栈 + H.264。
    /// 旧协议的 0x11 对极核固定声明 H.264，不存在「旧协议 JPEG」这一独立组合。
    case legacyH264 = 2

    /// 走哪套协议栈：新协议用 AE4i 档，旧协议用一代屏档（走 Zeeho62Legacy）。
    var profile: TailingDisplayProfile {
        switch self {
        case .newH264, .newJPEG: return .zeehoAE4i
        case .legacyH264: return .zeeho62
        }
    }

    /// 媒体协商是否声明 JPEG（仅新协议栈真正按此切换；旧协议自身固定 H.264）。
    var jpeg: Bool { self == .newJPEG }

    /// 是否为旧协议栈（NativeReceiver 据此路由到 Zeeho62Legacy）。
    var usesLegacyStack: Bool { profile == .zeeho62 }

    var title: String {
        switch self {
        case .newH264: return CWL("新协议 H.264")
        case .newJPEG: return CWL("新协议 JPEG")
        case .legacyH264: return CWL("旧协议 H.264")
        }
    }
}
