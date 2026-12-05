import Foundation

/// 一键诊断的 24 步定义（1.5.45）。步骤 id 固定，报告和车机页都用它。
struct DiagnosisStepDef {
    let id: String
    let title: String
    let phase: String
    /// 条件步骤：不适用时显示「跳过」，不计入失败。
    let optional: Bool

    init(_ id: String, _ title: String, phase: String, optional: Bool = false) {
        self.id = id
        self.title = title
        self.phase = phase
        self.optional = optional
    }
}

enum DiagnosisStepState: Equatable {
    case pending
    case running
    case ok
    case warn
    case fail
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

/// 24 步完整链：前置 8 + 连接 6 + 车机页 6 + 专项 2 + 结果 2。
enum DiagnosisCatalog {
    static func steps() -> [DiagnosisStepDef] {
        [
            .init("stop", "停止旧投屏", phase: "一、前置"),
            .init("version", "版本与机型", phase: "一、前置"),
            .init("memory", "内存与热状态", phase: "一、前置"),
            .init("disk", "可用存储", phase: "一、前置"),
            .init("wifi", "Wi-Fi 与本机 IP", phase: "一、前置"),
            .init("gateway", "IP / 网关同网段", phase: "一、前置"),
            .init("port", "10930 投屏端口", phase: "一、前置"),
            .init("target", "目标仪表 IP", phase: "一、前置"),

            .init("tcp", "PXC TCP 连接", phase: "二、连接"),
            .init("handshake", "10711 握手", phase: "二、连接"),
            .init("media", "媒体协商", phase: "二、连接"),
            .init("carplay", "CarPlay 源画面", phase: "二、连接"),
            .init("firstPull", "首帧拉取", phase: "二、连接"),
            .init("firstSend", "首帧送达仪表", phase: "二、连接"),

            .init("switchPage", "编码源切换", phase: "三、车机页"),
            .init("pageFirst", "车机页首帧", phase: "三、车机页"),
            .init("fps", "帧率采样 6 秒", phase: "三、车机页"),
            .init("stability", "低帧率 / 卡顿判定", phase: "三、车机页"),
            .init("switchBack", "回切 CarPlay", phase: "三、车机页"),
            .init("restore", "恢复验证", phase: "三、车机页"),

            .init("ae8", "AE8 强制新栈", phase: "四、专项", optional: true),
            .init("combos", "协议组合检测", phase: "四、专项", optional: true),

            .init("verdict", "失败规则判定", phase: "五、结果"),
            .init("report", "报告与上传分流", phase: "五、结果")
        ]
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
    let startedAt: Date
    let finishedAt: Date

    func text() -> String {
        var lines: [String] = []
        lines.append("result=\(outcomeText)")
        lines.append("version=\(version)(\(build))")
        lines.append("model=\(model)")
        lines.append("huName=\(huName ?? "-")")
        lines.append("size=\(sizeText ?? "-")")
        lines.append("target=\(target)")
        lines.append("startedAt=\(ISO8601DateFormatter().string(from: startedAt))")
        lines.append("finishedAt=\(ISO8601DateFormatter().string(from: finishedAt))")
        lines.append("duration=\(String(format: "%.1f", finishedAt.timeIntervalSince(startedAt)))s")
        for step in steps {
            let seconds = step.duration.map { String(format: "%.1fs", $0) } ?? "-"
            let detail = step.detail.isEmpty ? "" : " \(step.detail)"
            lines.append("step=\(step.def.id) state=\(stateText(step.state)) time=\(seconds)\(detail)")
        }
        return lines.joined(separator: "\n")
    }

    private var outcomeText: String {
        switch outcome {
        case .pass: return "pass"
        case .warning: return "warning"
        case .failed: return "fail"
        case .aborted: return "aborted"
        }
    }

    private func stateText(_ state: DiagnosisStepState) -> String {
        switch state {
        case .pending: return "pending"
        case .running: return "running"
        case .ok: return "ok"
        case .warn: return "warn"
        case .fail: return "fail"
        case .skipped: return "skipped"
        }
    }
}
