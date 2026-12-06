import Foundation

/// 「CF…ED」整车数据帧（1.5.70 从参考实现移植，纯 Foundation，暂未接 UI）。
/// 帧格式：`0x43 0x46("CF") | ADDR | LEN | DATA[LEN] | SUM8 | 0x45 0x44("ED")`，整帧 7+LEN 字节。
struct ZeehoCfFrame: Equatable {
    let addr: UInt8
    let payload: Data
    let sumOK: Bool
}

/// 流式拆帧器：处理粘包/半包、SUM8 校验，找不到帧头时丢弃无效前缀。
final class ZeehoCfStreamParser {
    static let maxPayload = 512

    private var buffer = [UInt8]()
    private(set) var totalFrames = 0
    private(set) var sumFailures = 0

    var onFrame: ((ZeehoCfFrame) -> Void)?

    func feed(_ data: Data) {
        buffer.append(contentsOf: data)
        drain()
    }

    private func drain() {
        while true {
            // 找帧头 43 46
            guard let start = buffer.indices.first(where: { index in
                index + 1 < buffer.count && buffer[index] == 0x43 && buffer[index + 1] == 0x46
            }) else {
                // 没有帧头：只留最后一个字节（可能是半个 0x43）
                if buffer.count > 1 { buffer.removeFirst(buffer.count - 1) }
                return
            }
            if start > 0 { buffer.removeFirst(start) }
            guard buffer.count >= 3 else { return }
            let len = Int(buffer[2])
            guard len <= Self.maxPayload else {
                buffer.removeFirst()
                continue
            }
            let total = 7 + len
            guard buffer.count >= total else { return }
            // 帧尾检查
            guard buffer[total - 2] == 0x45, buffer[total - 1] == 0x44 else {
                buffer.removeFirst()
                continue
            }
            let addr = buffer[1]
            let payload = Data(buffer[3..<(3 + len)])
            var sum: UInt8 = 0
            for index in 2..<(3 + len) { sum &+= buffer[index] }
            let sumOK = sum == buffer[3 + len]
            if !sumOK { sumFailures += 1 }
            totalFrames += 1
            buffer.removeFirst(total)
            onFrame?(ZeehoCfFrame(addr: addr, payload: payload, sumOK: sumOK))
        }
    }

    /// 编码一帧（单测/回放用）。
    static func encode(addr: UInt8, payload: Data) -> Data {
        var data = Data([0x43, 0x46, addr, UInt8(clamping: payload.count)])
        data.append(payload)
        var sum: UInt8 = 0
        for index in 2..<(4 + payload.count) { sum &+= data[index] }
        data.append(sum)
        data.append(contentsOf: [0x45, 0x44])
        return data
    }
}
