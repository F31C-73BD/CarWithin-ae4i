// Adapted from xmz28/ninebot_pro: NinebotPro/Networking/TailingProtocol.swift
import Foundation

/// 台铃 PXC 控制、ReqBase 配套通道和逐帧 JPEG；与九号 RTP 分开。
enum TailingProtocol {
    struct Control: Equatable {
        let command: UInt32
        let identifier: UInt32
        let payload: Data
    }

    struct Auxiliary: Equatable {
        let command: UInt16
        let token: UInt32
        let payload: Data
    }

    static func control(_ command: UInt32, identifier: UInt32 = 0, payload: Data = Data()) throws -> Data {
        guard payload.count <= 65_536 - 16 else { throw TailingError.protocolFailure(CWL("控制帧过长")) }
        let size = UInt32(16 + payload.count)
        var data = Data()
        for value in [command, size, command ^ size, identifier] { data.appendLE(value) }
        data.append(payload)
        return data
    }

    static func readControl(_ read: (Int) throws -> Data) throws -> Control {
        let head = try read(16)
        guard head.count == 16 else { throw TailingError.protocolFailure(CWL("控制头截断")) }
        let command = head.uint32LE(0), length = Int(head.uint32LE(4))
        guard (16...65_536).contains(length), head.uint32LE(8) == command ^ UInt32(length) else {
            throw TailingError.protocolFailure(CWL("控制帧长度或异或校验错误"))
        }
        // iOS 样本第 4 字段存在非零值；保存并在回复时回显，不将其强制视为零。
        let payload = try read(length - 16)
        guard payload.count == length - 16 else { throw TailingError.protocolFailure(CWL("控制载荷截断")) }
        return Control(command: command, identifier: head.uint32LE(12), payload: payload)
    }

    /// MotoPlay waits for an empty, identifier-preserving ack for these notifications.
    /// Commands that require a response body retain their dedicated handlers.
    static func zeehoExtensionReply(to request: Control, profile: TailingDisplayProfile) throws -> Data? {
        // 上游 1.0.8 再收窄（commit 9bf32c58）：AE4i Pro+ 只确认 0x103b0，
        // 其余扩展通知不回，避免宽回让仪表把某些通知当成已处理。
        guard profile == .zeehoSEPlus
            || (profile == .zeehoAE4i && request.command == 0x103b0) else { return nil }
        switch request.command {
        case 0x103b0, 0x103a0, 0x10470, 0x104a0, 0x10020:
            return try control(request.command + 1, identifier: request.identifier)
        default:
            return nil
        }
    }

    static func auxiliary(_ command: UInt16, token: UInt32 = 0, payload: Data = Data()) throws -> Data {
        guard payload.count <= 8_192 else { throw TailingError.protocolFailure(CWL("媒体控制帧过长")) }
        var data = Data()
        data.appendLE(command); data.appendLE(UInt16(payload.count)); data.appendLE(token)
        data.append(payload)
        return data
    }

    static func readAuxiliary(_ read: (Int) throws -> Data) throws -> Auxiliary {
        let head = try read(8)
        guard head.count == 8 else { throw TailingError.protocolFailure(CWL("媒体控制头截断")) }
        let length = Int(head.uint16LE(2))
        guard length <= 8_192 else { throw TailingError.protocolFailure(CWL("媒体控制载荷过长")) }
        let payload = try read(length)
        guard payload.count == length else { throw TailingError.protocolFailure(CWL("媒体控制载荷截断")) }
        return Auxiliary(command: head.uint16LE(0), token: head.uint32LE(4), payload: payload)
    }

    /// 0x11 媒体配置回应：encoder(4) + width(2) + height(2)。
    /// 【屎山标记】曾经照抄春风追加过一个 ext 字节（body[29]），未经验证且已回退；
    /// 这一版保留空参数位以防回滚，下一版确认稳定后删除 ext 形参。
    static func mediaConfiguration(size: InstrumentFrameSize, h264: Bool) -> Data {
        var payload = Data()
        payload.appendLE(UInt32(h264 ? 2 : 1))
        payload.appendLE(UInt16(size.width))
        payload.appendLE(UInt16(size.height))
        // 【屎山标记】原先这里有 payload.append(ext)，已回退删除（见上方注释）。
        return payload
    }

    static func jpeg(_ jpeg: Data) throws -> Data {
        guard jpeg.count >= 4, jpeg.count <= 8 * 1_024 * 1_024,
              jpeg.starts(with: [0xff, 0xd8]), jpeg.suffix(2) == Data([0xff, 0xd9]) else {
            throw TailingError.protocolFailure(CWL("JPEG 不完整或过长"))
        }
        var data = Data()
        data.appendLE(UInt32(jpeg.count)); data.append(jpeg)
        return data
    }

    static func h264(_ accessUnit: Data, includePrefix: Bool) throws -> Data {
        guard accessUnit.count > 4, accessUnit.count <= 8 * 1_024 * 1_024,
              accessUnit.starts(with: [0, 0, 0, 1]) else {
            throw TailingError.protocolFailure(CWL("H.264 Annex B 帧无效或过长"))
        }
        var data = Data(count: includePrefix ? 8 : 0)
        data.appendLE(UInt32(accessUnit.count))
        data.append(accessUnit)
        return data
    }

    static func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func object(_ data: Data) throws -> [String: Any] {
        // 官方 iOS 的部分 JSON 以 NUL 结尾。
        var payload = data
        while payload.last == 0 { payload.removeLast() }
        guard let object = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            throw TailingError.protocolFailure(CWL("控制 JSON 无效"))
        }
        return object
    }

    struct ButtonEvent: Equatable {
        let code: Int
        let type: Int
    }

    /// 0x10350 的 {"code":..,"type":..}；type=0 是松开，1/2 是按下。
    static func buttonEvent(_ data: Data) -> ButtonEvent? {
        guard let object = try? object(data),
              let code = number(object["code"]),
              let type = number(object["type"]) else { return nil }
        return ButtonEvent(code: code, type: type)
    }

    /// 0x20 媒体屏按键帧：第 0 字节是事件类型，第 8 字节是 0x0412/0x0414。
    static func screenKeyValue(_ data: Data) -> Int16? {
        guard data.count >= 10 else { return nil }
        let value = data.uint16LE(8)
        guard value != 0 else { return nil }
        return Int16(bitPattern: value)
    }

    private static func number(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber else { return nil }
        // JSON 的 true/false 也会桥接成 NSNumber，用 objCType 排除。
        guard String(cString: number.objCType) != "c" else { return nil }
        return number.intValue
    }
}

extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }

    func uint16LE(_ offset: Int) -> UInt16 {
        UInt16(self[startIndex + offset]) | UInt16(self[startIndex + offset + 1]) << 8
    }

    func uint32LE(_ offset: Int) -> UInt32 {
        UInt32(uint16LE(offset)) | UInt32(uint16LE(offset + 2)) << 16
    }
}

enum TailingError: LocalizedError {
    case protocolFailure(String)
    case timeout(String)
    case closed
    case system(String, Int32)
    case channel(String, Error)

    var errorDescription: String? {
        switch self {
        case .protocolFailure(let text): return CWL("仪表协议错误：{1}", [text])
        case .timeout(let text): return CWL("仪表连接超时：{1}", [text])
        case .closed: return CWL("仪表会话已关闭")
        case .channel(let name, let error): return "\(name)：\(error.localizedDescription)"
        case .system(let text, let code): return CWL("仪表{1}失败（{2}）", [String(describing: text), String(describing: code)])
        }
    }
}

/// 把各协议层的中文原始错误翻译成用户看得懂、能照做的提示。
/// 原始错误仍照常写日志，这里只影响界面显示。
enum InstrumentErrorText {
    static func friendly(_ raw: String) -> String {
        // AE4i 最常见的失败：10922/身份都通了，但仪表不回连 10711，因此没有 0x10 媒体配置。
        // 这条要放在“原文带操作建议就直接返回”之前，否则会被原文的“请确认…”吞掉。
        if raw.contains("10711") || raw.contains("媒体通道") {
            return "仪表没有回连媒体通道（10711）：请确认仪表已亮屏并停在投屏页，然后再点启动。"
        }
        // 原文已经带了操作建议（作者写的具体提示）就原样保留，避免被概括掉。
        for hint in ["请核对", "请确认", "请检查", "请打开", "请再试", "请先"] where raw.contains(hint) {
            return raw
        }
        if raw.contains("拒绝连接") || raw.contains("refused (61)") || raw.contains("code == 61") {
            return "仪表端口拒绝连接：可能是仪表没打开互联/投屏页，或者官方 App 还占着连接。请先退出官方 App，再确认仪表互联页面已打开，然后重试。"
        }
        if raw.contains("未返回 OK") || raw.contains("未返回") {
            return "仪表没有返回参数：确认仪表已打开互联页面，IP 和端口填写正确后重试。"
        }
        if raw.contains("10930") {
            return "连不上仪表的通知端口（10930）：仪表可能没打开投屏页，或这台仪表用的是另一套协议。可以先在「车型选择」里换一个同品牌型号再试。"
        }
        if raw.contains("会话已关闭") || raw.contains("会话已断开") {
            return "仪表在协商或推流阶段断开了连接：多半是车型或分辨率不匹配。请换一个型号再试（分辨率相同的型号也可以试）。"
        }
        if raw.contains("配置不符") || raw.contains("媒体尺寸") {
            return "仪表分辨率与当前车型不匹配：请在「输出设置 → 车型选择」里选对应分辨率的那一款。"
        }
        if raw.contains("自动查找未发现") || raw.contains("未发现仪表") {
            return "没找到仪表：确认手机连着仪表 Wi-Fi，并在仪表上打开投屏；也可以关掉「自动查找仪表 IP」手动填地址。"
        }
        if raw.contains("未收到仪表回应") {
            return "仪表没有回应：确认仪表 IP 填对、手机和仪表在同一个 Wi-Fi 下。"
        }
        if raw.contains("连接被重置") || raw.contains("Connection reset") {
            return "连接被仪表重置：通常是仪表退出了投屏页或 Wi-Fi 抖动，重试一次通常能好。"
        }
        if raw.contains("超时") || raw.contains("timeout") {
            return "仪表没有响应（超时）：确认仪表已打开投屏、Wi-Fi 稳定后再试。"
        }
        if raw.contains("MFi") || raw.contains("身份") {
            return "MFi 身份异常：请在「关于」页重新导入身份文件。"
        }
        return raw
    }
}
