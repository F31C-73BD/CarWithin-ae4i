import CoreGraphics
import CoreText
import CoreVideo
import Foundation

/// 车机黑底诊断页的一行状态。
struct ZeehoDiagnosticLine: Equatable {
    enum Level: Equatable {
        case pending
        case running
        case ok
        case fail
        case warn
        case info
    }

    var text: String
    var level: Level = .pending
}

/// 车机黑底诊断页：一帧一个状态快照，由 ZeehoOutput 的输出队列渲染。
struct ZeehoDiagnosticPage: Equatable {
    var title = ""
    var subtitle = ""
    var phase = ""
    var lines: [ZeehoDiagnosticLine] = []
    var footer = ""
    /// 例如「12/24」；为空时不画。
    var progressText = ""

    var completedCount: Int {
        lines.filter { $0.level == .ok || $0.level == .fail || $0.level == .warn }.count
    }

    var progress: Double {
        lines.isEmpty ? 0 : Double(completedCount) / Double(lines.count)
    }
}

/// 黑底诊断页渲染器。只在 ZeehoOutput 的输出队列调用：
/// UIKit 的 UIGraphicsImageRenderer 要求主线程，后台会崩溃（测试画面已有实测）。
final class ZeehoDiagnosticCanvas {
    private var pools: [String: CVPixelBufferPool] = [:]
    private var fonts: [String: CTFont] = [:]
    private var cachedPage: ZeehoDiagnosticPage?
    private var cachedBuffer: CVPixelBuffer?
    private var cachedSecond = -1
    private static let colorSpace = CGColorSpaceCreateDeviceRGB()
    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private func pool(width: Int, height: Int) -> CVPixelBufferPool? {
        let key = "\(width)x\(height)"
        if let pool = pools[key] { return pool }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferPoolMinimumBufferCountKey: 3
        ]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess,
              let pool else { return nil }
        pools[key] = pool
        return pool
    }

    /// 渲染一帧诊断页。可在输出队列调用。
    /// 页面内容不变时按秒复用同一帧，避免 60 FPS 反复重画文字。
    func render(_ page: ZeehoDiagnosticPage, width: Int, height: Int) -> CVPixelBuffer? {
        guard width > 0, height > 0 else { return nil }
        let second = Int(Date().timeIntervalSince1970)
        if let cached = cachedBuffer, cachedPage == page, cachedSecond == second,
           CVPixelBufferGetWidth(cached) == width, CVPixelBufferGetHeight(cached) == height {
            return cached
        }
        var buffer: CVPixelBuffer?
        if let pool = pool(width: width, height: height) {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        }
        guard let buffer, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: Self.colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
            return nil
        }
        draw(page, in: context, size: CGSize(width: width, height: height))
        cachedPage = page
        cachedBuffer = buffer
        cachedSecond = second
        return buffer
    }

    private func draw(_ page: ZeehoDiagnosticPage, in context: CGContext, size: CGSize) {
        let width = size.width
        let height = size.height
        let margin = max(12, width * 0.045)
        context.setFillColor(CGColor(red: 0.035, green: 0.045, blue: 0.07, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))

        let titleSize = max(22, height * 0.075)
        let subSize = max(12, height * 0.041)
        let lineSize = max(13, height * 0.047)
        let footSize = max(10, height * 0.033)

        // 顶部进度条
        let progress = CGFloat(min(1, max(0.02, page.progress)))
        context.setFillColor(CGColor(red: 0.16, green: 0.62, blue: 0.85, alpha: 0.85))
        context.fill(CGRect(x: 0, y: height - 3, width: width * progress, height: 3))

        drawText(page.title, in: context, x: margin, y: height - margin - titleSize,
                 maxWidth: width - margin * 2 - width * 0.18, size: titleSize, bold: true,
                 color: CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        drawText(Self.clock.string(from: Date()), in: context, x: width - margin - width * 0.16,
                 y: height - margin - titleSize, maxWidth: width * 0.16, size: subSize, bold: false,
                 color: CGColor(red: 0.55, green: 0.62, blue: 0.72, alpha: 1), alignRight: true)
        drawText(page.subtitle, in: context, x: margin, y: height - margin - titleSize - subSize * 1.8,
                 maxWidth: width - margin * 2 - width * 0.18, size: subSize, bold: false,
                 color: CGColor(red: 0.6, green: 0.67, blue: 0.76, alpha: 1))
        if !page.progressText.isEmpty {
            drawText(page.progressText, in: context, x: width - margin - width * 0.16,
                     y: height - margin - titleSize - subSize * 1.8, maxWidth: width * 0.16,
                     size: lineSize * 0.95, bold: true,
                     color: CGColor(red: 0.4, green: 0.82, blue: 1, alpha: 1), alignRight: true)
        }

        var y = height - margin - titleSize - subSize * 1.8 - lineSize * 1.5
        if !page.phase.isEmpty {
            drawText(page.phase, in: context, x: margin, y: y,
                     maxWidth: width - margin * 2, size: lineSize, bold: true,
                     color: CGColor(red: 1, green: 0.82, blue: 0.24, alpha: 1))
            y -= lineSize * 1.7
        }

        let gap = lineSize * 1.42
        let maxLines = max(1, Int((y - margin - footSize * 2.2) / gap))
        let shown = Array(page.lines.prefix(maxLines))
        for line in shown {
            let color = Self.color(for: line.level)
            drawText(Self.symbol(for: line.level), in: context, x: margin, y: y - lineSize,
                     maxWidth: lineSize * 1.8, size: lineSize, bold: true, color: color)
            drawText(line.text, in: context, x: margin + lineSize * 2.1, y: y - lineSize,
                     maxWidth: width - margin * 2 - lineSize * 2.1, size: lineSize, bold: false, color: color)
            y -= gap
        }
        if page.lines.count > shown.count {
            drawText(CWL("还有 {1} 项…", [String(page.lines.count - shown.count)]), in: context,
                     x: margin + lineSize * 2.1, y: y - lineSize, maxWidth: width - margin * 2,
                     size: lineSize * 0.8, bold: false,
                     color: CGColor(red: 0.5, green: 0.53, blue: 0.6, alpha: 1))
        }

        if !page.footer.isEmpty {
            drawText(page.footer, in: context, x: margin, y: margin,
                     maxWidth: width - margin * 2, size: footSize, bold: false,
                     color: CGColor(red: 0.52, green: 0.57, blue: 0.65, alpha: 1))
        }
    }

    private func drawText(_ text: String, in context: CGContext, x: CGFloat, y: CGFloat,
                          maxWidth: CGFloat, size: CGFloat, bold: Bool, color: CGColor,
                          alignRight: Bool = false) {
        guard !text.isEmpty, maxWidth > 1, size > 1 else { return }
        let font = font(size: size, bold: bold)
        let attributes: [NSAttributedString.Key: Any] = [
            kCTFontAttributeName as NSAttributedString.Key: font,
            kCTForegroundColorAttributeName as NSAttributedString.Key: color
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        var drawLine = line
        if CTLineGetTypographicBounds(line, nil, nil, nil) > Double(maxWidth) {
            let token = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
            if let truncated = CTLineCreateTruncatedLine(line, Double(maxWidth), .end, token) {
                drawLine = truncated
            }
        }
        let lineWidth = CGFloat(CTLineGetTypographicBounds(drawLine, nil, nil, nil))
        context.textPosition = CGPoint(x: alignRight ? x + maxWidth - lineWidth : x, y: y)
        CTLineDraw(drawLine, context)
    }

    private func font(size: CGFloat, bold: Bool) -> CTFont {
        let key = String(format: "%.1f-%d", size, bold ? 1 : 0)
        if let cached = fonts[key] { return cached }
        let base = CTFontCreateUIFontForLanguage(.system, size, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let font: CTFont
        if bold, let bolded = CTFontCreateCopyWithSymbolicTraits(base, size, nil, .boldTrait, .boldTrait) {
            font = bolded
        } else {
            font = base
        }
        fonts[key] = font
        return font
    }

    private static func symbol(for level: ZeehoDiagnosticLine.Level) -> String {
        switch level {
        case .ok: return "✓"
        case .fail: return "✗"
        case .warn: return "!"
        case .running: return "▶"
        case .info: return "i"
        case .pending: return "·"
        }
    }

    private static func color(for level: ZeehoDiagnosticLine.Level) -> CGColor {
        switch level {
        case .ok: return CGColor(red: 0.36, green: 0.86, blue: 0.45, alpha: 1)
        case .fail: return CGColor(red: 1, green: 0.38, blue: 0.38, alpha: 1)
        case .warn: return CGColor(red: 1, green: 0.68, blue: 0.24, alpha: 1)
        case .running: return CGColor(red: 0.4, green: 0.82, blue: 1, alpha: 1)
        case .info: return CGColor(red: 0.75, green: 0.82, blue: 0.9, alpha: 1)
        case .pending: return CGColor(red: 0.55, green: 0.58, blue: 0.64, alpha: 1)
        }
    }
}
