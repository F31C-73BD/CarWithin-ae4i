import Darwin
import Foundation

/// 一键诊断的 30 步定义（1.5.46，0–29）。报告和车机页都用它。
struct DiagnosisStepDef {
    let id: String
    let title: String
    let phase: String
    /// 动作 / 检查内容（报告和指南用）。
    let action: String
    /// 这一步时车机显示什么：无 / 黑底页 / 动态测试图 / CarPlay。
    let screen: String
    /// 失败处理（用户可读）。
    let failure: String
    /// 解决办法（排查指南用）。
    let fix: String
    /// 条件步骤：不适用时显示「跳过」，不计入失败。
    let optional: Bool
    /// 失败时是否上传诊断包。
    let upload: Bool

    init(_ id: String, _ title: String, phase: String,
         action: String, screen: String, failure: String, fix: String,
         optional: Bool = false, upload: Bool = true) {
        self.id = id
        self.title = title
        self.phase = phase
        self.action = action
        self.screen = screen
        self.failure = failure
        self.fix = fix
        self.optional = optional
        self.upload = upload
    }
}

enum DiagnosisStepState: Equatable {
    case pending
    case running
    case ok
    case warn
    case fail
    /// 当前拿不到回执，只记录，不影响结论。
    case info
    case skipped
}

struct DiagnosisRunStep {
    let def: DiagnosisStepDef
    var state: DiagnosisStepState = .pending
    var detail: String = ""
    var startedAt: Date?
    var duration: TimeInterval?
}

enum DiagnosisOutcome: Equatable {
    case pass
    case warning
    case failed
    case aborted
}

/// 30 步完整链：前置 6 + 网络/PXC 10 + 编码/测试图 3 + CarPlay 9 + 恢复/汇总 3。
enum DiagnosisCatalog {
    static func steps() -> [DiagnosisStepDef] {
        [
            .init("0", "安全确认", phase: "一、前置阶段",
                  action: "提示诊断会中断当前投屏，请停车操作；确认后停止旧投屏",
                  screen: "无（PXC 未通）", failure: "用户取消 → 关闭面板",
                  fix: "停在安全位置后重新开始。", upload: false),
            .init("1", "环境隔离", phase: "一、前置阶段",
                  action: "临时关闭自动重连、BLE 自动启动、自动唤醒、BMS 轮询；确认 App 前台",
                  screen: "无", failure: "无法关闭 → 终止",
                  fix: "到设置里先关自动启动/唤醒，退出重进。", upload: false),
            .init("2", "端口释放", phase: "一、前置阶段",
                  action: "停流后等 2–3 秒，确认 7000/10922/10711/10710 释放",
                  screen: "无", failure: "仍占用 → 终止",
                  fix: "结束其他投屏 App，等 3 秒再试。", upload: false),
            .init("3", "环境/版本", phase: "一、前置阶段",
                  action: "App 版本、iOS、机型、车型档、其他极核是否已填",
                  screen: "无", failure: "信息不全 → 终止",
                  fix: "补全车型，或选「其他极核」手动输入。", upload: false),
            .init("4", "MFi 身份预检", phase: "一、前置阶段",
                  action: "身份文件存在、可读、可载入",
                  screen: "无", failure: "缺失/损坏 → 终止",
                  fix: "重新导入 MFi 身份，或重装 App。", upload: false),
            .init("5", "资源检查", phase: "一、前置阶段",
                  action: "App 内存、系统可用内存、热状态、低电量模式",
                  screen: "无", failure: "热严重/内存极低 → 警告，继续",
                  fix: "重启 App，关闭相机/录屏。", upload: false),

            .init("6", "网络接口", phase: "二、网络与 PXC 链路",
                  action: "是否 Wi-Fi、蜂窝、VPN、IPv6-only；本地网络权限推断",
                  screen: "无", failure: "蜂窝/VPN/IPv6-only → 终止",
                  fix: "连仪表 Wi-Fi，关 VPN，确保有 IPv4。", upload: false),
            .init("7", "IP / 网关", phase: "二、网络与 PXC 链路",
                  action: "本机 IPv4、网关、前三段一致",
                  screen: "无", failure: "不同段 → 终止",
                  fix: "断开重连仪表热点，或手动填网关。", upload: false),
            .init("8", "10930 探测", phase: "二、网络与 PXC 链路",
                  action: "发发现包，3 秒超时，重试 2 次；记录耗时",
                  screen: "无", failure: "无应答 → 终止",
                  fix: "官方 App 打开「投屏导航」再划掉，等 3 秒重试；AE8 必须先在官方 App 打开投屏导航。", upload: false),
            .init("9", "端口绑定", phase: "二、网络与 PXC 链路",
                  action: "10922/10711/10710 监听",
                  screen: "无", failure: "被占 → 终止",
                  fix: "关官方 App / 其他投屏。", upload: false),
            .init("selftest", "本机传输自检", phase: "二、网络与 PXC 链路",
                  action: "本机 CoreAccessories 端点发布测试",
                  screen: "无", failure: "失败 → 终止",
                  fix: "本机 iAP2 不可用：重启手机/还原网络。", upload: true),
            .init("10", "PXC 握手", phase: "二、网络与 PXC 链路",
                  action: "仪表反连 10922，媒体身份校验",
                  screen: "黑底页", failure: "终止，提示旧会话/车型",
                  fix: "仪表重启，确认车型；旧会话重试一次。"),
            .init("11", "仪表身份", phase: "二、网络与 PXC 链路",
                  action: "读 HUName、上报尺寸、固件/能力；与所选车型对比",
                  screen: "黑底页", failure: "不一致 → 警告，继续",
                  fix: "换正确车型档，记录继续。"),
            .init("12", "能力协商", phase: "二、网络与 PXC 链路",
                  action: "0x10020 能力、0x103a0 媒体配置",
                  screen: "黑底页", failure: "解析失败 → 终止",
                  fix: "换新协议车型，导出抓包反馈。"),
            .init("13", "媒体回显", phase: "二、网络与 PXC 链路",
                  action: "仪表回显尺寸/编码是否与协商一致",
                  screen: "黑底页", failure: "不一致 → 终止",
                  fix: "重启 App，换组合再试。"),
            .init("14", "10711 辅助", phase: "二、网络与 PXC 链路",
                  action: "仪表回连、媒体配置",
                  screen: "黑底页", failure: "回连失败 → 终止",
                  fix: "仪表重启，关官方 App。"),
            .init("15", "启动投屏", phase: "二、网络与 PXC 链路",
                  action: "发启动序列，等 ACK；旧会话重试 1 次",
                  screen: "黑底页", failure: "无 ACK → 终止",
                  fix: "结束官方 App/旧会话，再试一次。"),

            .init("16", "编码器会话", phase: "三、编码与测试图",
                  action: "创建编码器、编码首帧",
                  screen: "黑底页", failure: "重建 1 次，仍失败终止",
                  fix: "重启 App、降分辨率/帧率。"),
            .init("17", "测试图帧率", phase: "三、编码与测试图",
                  action: "切动态诊断图，8–10 秒，记录 fps/码率/掉帧",
                  screen: "动态测试图", failure: "低于目标一半 → 警告，继续",
                  fix: "降分辨率/帧率，继续记录。"),
            .init("18", "测试图到仪表", phase: "三、编码与测试图",
                  action: "测试图首帧、仪表 ACK、黑帧检测",
                  screen: "动态测试图", failure: "失败终止，仪表解码问题",
                  fix: "反馈仪表型号和抓包。"),

            .init("19", "CarPlay 端口 / MFi", phase: "四、CarPlay",
                  action: "7000 空闲、MFi 实际加载",
                  screen: "黑底页", failure: "失败终止；MFi 缺失不上传",
                  fix: "关其他 CarPlay App；重装或重新导入 MFi。"),
            .init("20", "控制连接", phase: "四、CarPlay",
                  action: "请求 CarPlay，等 7000 控制连接",
                  screen: "黑底页", failure: "终止",
                  fix: "检查 CarPlay 设置/限制，重启手机。"),
            .init("21", "会话协商", phase: "四、CarPlay",
                  action: "features、RECORD、modesChanged",
                  screen: "黑底页", failure: "终止",
                  fix: "重启 CarPlay/手机。"),
            .init("22", "首帧", phase: "四、CarPlay",
                  action: "等源画面，10 秒，重试 1 次",
                  screen: "黑底页→CarPlay", failure: "终止",
                  fix: "重启 CarPlay/手机；旧 iOS 常见。"),
            .init("23", "真实内容 3 秒", phase: "四、CarPlay",
                  action: "记录 fps/码率/编码/分辨率/延迟",
                  screen: "CarPlay", failure: "警告继续",
                  fix: "降分辨率/帧率。"),
            .init("input", "触摸/按键链路", phase: "四、CarPlay",
                  action: "注入一次触摸事件，验证输入链路",
                  screen: "CarPlay", failure: "警告继续",
                  fix: "仪表上没反应：重启 CarPlay/手机。", upload: false),
            .init("keylisten", "按键监听", phase: "四、CarPlay",
                  action: "记录 0x10350/0x20 原始按键帧",
                  screen: "CarPlay", failure: "没收到 → 警告",
                  fix: "确认仪表是否发送按键帧；不发需换通道。", upload: false),
            .init("24", "源变化观察", phase: "四、CarPlay",
                  action: "观察 2 秒分辨率/编码是否变化",
                  screen: "CarPlay", failure: "变化 → 警告，记录",
                  fix: "记录变化，继续。"),
            .init("25", "切回黑底页", phase: "四、CarPlay",
                  action: "编码源切到诊断页，CarPlay 不关",
                  screen: "黑底页", failure: "失败仍显示黑底页结果",
                  fix: "退出重进，重试。", upload: false),
            .init("26", "仪表 ACK / 关键帧", phase: "四、CarPlay",
                  action: "关键帧请求→到达时间、黑帧",
                  screen: "黑底页", failure: "警告继续",
                  fix: "记录；持续失败反馈抓包。"),
            .init("27", "恢复 CarPlay", phase: "五、恢复与汇总",
                  action: "切回 CarPlay，请求关键帧",
                  screen: "CarPlay", failure: "失败提示，上传",
                  fix: "退出重进，降低分辨率。"),
            .init("28", "恢复验证", phase: "五、恢复与汇总",
                  action: "恢复后 2 秒 fps/首帧",
                  screen: "CarPlay", failure: "失败/警告",
                  fix: "重启 CarPlay/手机。"),
            .init("ae8", "AE8 新协议", phase: "五、恢复与汇总",
                  action: "AE8 诊断期间强制新协议并验证握手",
                  screen: "CarPlay", failure: "失败 → 提示旧协议/新协议",
                  fix: "AE8 先开官方 App；仍失败反馈抓包。",
                  optional: true, upload: false),
            .init("combos", "组合检测", phase: "五、恢复与汇总",
                  action: "全系自适应下 3 组 × 3 轮稳定性轮测",
                  screen: "动态测试图", failure: "部分/全部失败 → 警告",
                  fix: "记录推荐组合；可跳过。",
                  optional: true, upload: false),
            .init("rapid", "快速启停", phase: "五、恢复与汇总",
                  action: "连续停止→启动 3 次，每次验证首帧",
                  screen: "黑底页", failure: "失败 → 警告",
                  fix: "记录；持续失败反馈抓包。",
                  optional: true, upload: false),
            .init("stability", "5 分钟稳定性", phase: "五、恢复与汇总",
                  action: "连续 5 分钟采样 FPS/断流",
                  screen: "黑底页", failure: "掉帧/断流 → 警告",
                  fix: "记录曲线；持续掉帧反馈抓包。",
                  optional: true, upload: false),
            .init("29", "上传通道 / 汇总", phase: "五、恢复与汇总",
                  action: "服务器可达性、写报告",
                  screen: "黑底结果页", failure: "只警告",
                  fix: "报告已保存，联网后补传。", upload: false)
        ]
    }
}

/// 本机端口是否空闲（用于端口释放/绑定检查）。
enum PortProbe {
    /// 1.5.89：可以指定本机地址探测，避免 0.0.0.0 和本机自己的监听互相打架。
    static func isFree(_ port: UInt16, on ip: String? = nil) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        if let ip, !ip.isEmpty, let parsed = parseIPv4(ip) {
            addr.sin_addr.s_addr = parsed
        } else {
            addr.sin_addr.s_addr = in_addr_t(0)
        }
        let result = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    private static func parseIPv4(_ text: String) -> in_addr_t? {
        var addr = in_addr()
        guard inet_pton(AF_INET, text, &addr) == 1 else { return nil }
        return addr.s_addr
    }
}

/// 诊断报告：固定字段，上传与本地展示共用。
struct DiagnosisReport {
    let version: String
    let build: Int
    let model: String
    let huName: String?
    let sizeText: String?
    let target: String
    let steps: [DiagnosisRunStep]
    let outcome: DiagnosisOutcome
    /// 201：结论里那句原因（断点在 CarPlay 时会写明走到哪一步），报告里也留一份。
    let reason: String
    let startedAt: Date
    let finishedAt: Date
    /// 1.6.2：故障诊断的【10 组结果】固定段（含每组基线与阶段 B 探测记录）。
    var faultSummary: String? = nil
    /// 1.6.8：本次画面尺寸是仪表报的(reported)、按车型表推的(table)，还是保底 800×480(fallback)。
    var sizeSource: String? = nil
    /// 1.6.11：手机是否真的发起了视频画面请求；只记录，不参与结论判定。
    var carPlayVideoRequested: Bool? = nil

    func text() -> String {
        var lines: [String] = []
        lines.append("result=\(outcomeText)")
        if !reason.isEmpty {
            lines.append("原因=\(reason.replacingOccurrences(of: "\n", with: " | "))")
        }
        lines.append("version=\(version)(\(build))")
        lines.append("model=\(model)")
        lines.append("huName=\(huName ?? "-")")
        lines.append("size=\(sizeText ?? "-")")
        if let sizeSource, !sizeSource.isEmpty {
            lines.append("sizeSource=\(sizeSource)")
        }
        lines.append("target=\(target)")
        if let carPlayVideoRequested {
            lines.append("videoRequested=\(carPlayVideoRequested ? "是" : "否")")
        }
        lines.append("startedAt=\(ISO8601DateFormatter().string(from: startedAt))")
        lines.append("finishedAt=\(ISO8601DateFormatter().string(from: finishedAt))")
        lines.append("duration=\(String(format: "%.1f", finishedAt.timeIntervalSince(startedAt)))s")
        if let faultSummary, !faultSummary.isEmpty {
            lines.append("")
            lines.append("[10 组结果]")
            lines.append(contentsOf: faultSummary.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
        }
        for (index, step) in steps.enumerated() {
            let seconds = step.duration.map { String(format: "%.1fs", $0) } ?? "-"
            let detail = step.detail.isEmpty ? "" : " \(step.detail)"
            lines.append("step=\(index + 1) state=\(stateText(step.state)) time=\(seconds)\(detail)")
        }
        return lines.joined(separator: "\n")
    }

    /// 200：报告给用户看，状态一律中文（记号名 result/state 保留，方便按行统计）。
    private var outcomeText: String {
        switch outcome {
        case .pass: return "通过"
        case .warning: return "通过（有警告）"
        case .failed:
            // 1.6.8：只要失败里有「未测」项（例如没按车把按键），就不判失败，判「未完成」，
            // 免得用户看到红灯又白传一遍日志。
            if steps.contains(where: { $0.detail.contains("未测") }) { return "未完成" }
            return "失败"
        case .aborted: return "已中止"
        }
    }

    private func stateText(_ state: DiagnosisStepState) -> String {
        switch state {
        case .pending: return "待检"
        case .running: return "进行中"
        case .ok: return "通过"
        case .warn: return "警告"
        case .fail: return "失败"
        case .info: return "已记录"
        case .skipped: return "已跳过"
        }
    }
}

/// 200：稳定性检测跑完给出的推荐设置（只收这轮实测能确认、又能写进设置的项目）。
struct DiagnosisRecommendedSettings {
    /// 极核 AE8 类车的三个实验开关（其余车型这一项为 nil，不显示）。
    struct Connection {
        let fallbackChannel: Bool
        let phoneScreen: Bool
        let noSupportExtension: Bool
        var text: String {
            [fallbackChannel ? CWL("备用通道") : CWL("正常通道"),
             phoneScreen ? CWL("报手机尺寸") : CWL("报仪表尺寸"),
             noSupportExtension ? CWL("不报支持扩展") : CWL("报支持扩展")].joined(separator: " · ")
        }
    }

    let model: String
    let size: InstrumentFrameSize?
    let sizeText: String?
    let connection: Connection?
    let frameRate: ZeehoFrameRate?
    let bitrate: ZeehoBitrate?
    let keysText: String?

    /// 尺寸和帧率都没测到：没有可推荐的东西，不弹窗。
    var isEmpty: Bool { size == nil && frameRate == nil }
}
