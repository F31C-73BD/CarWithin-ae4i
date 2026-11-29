import Foundation

/// Keep 480 instruments on their original 480-line output. 484/488 instruments
/// (AE6 / AE4 Pro / AE5i Pro) decode at their own height, so echo it back verbatim.
struct Zeeho62MediaSize: Equatable {
    let width: Int
    let height: Int
    static let standard = Self(width: 1024, height: 480)

    static func negotiate(width: Int, height: Int) throws -> Self {
        // 全系自适应 / 一代屏要接住各种面板（AE3 Pro / SE+ 的 1600×770 等）：
        // 与 TailingDisplayProfile.zeeho62 的 outputSize 保持同一范围，偶数、横向。
        guard (480...2048).contains(width), (272...1080).contains(height),
              width >= height, width.isMultiple(of: 2), height.isMultiple(of: 2) else {
            throw TailingError.protocolFailure("极核 6.2 寸不支持尺寸：\(width)×\(height)")
        }
        // 480 的面板保持原 480 输出；484/488 及其它面板按上报原样回显。
        if height == 480 { return .standard }
        return Self(width: width, height: height)
    }
}
