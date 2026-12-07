import CoreGraphics
import CoreText
import CoreVideo
import Foundation

/// 车机黑底诊断页的一行状态。
struct ZeehoDiagnosticLine {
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

struct ZeehoDiagnosticStepView: Equatable {
    var id: String
    var text: String
    var detail: String
    var level: ZeehoDiagnosticLine.Level
    var number: Int = 0
}

struct ZeehoDiagnosticPhaseView: Equatable {
    var title: String
    var steps: [ZeehoDiagnosticStepView]
}

struct ZeehoComboCell: Equatable {
    var title = ""
    var size = "-"
    var result = "待测"
    var level: ZeehoDiagnosticLine.Level = .pending
}

struct ZeehoComboBoard: Equatable {
    var cells: [ZeehoComboCell] = []
    var currentIndex: Int = -1
}

/// 车机黑底诊断页：单列滚动；组合检测时显示 3×3 进度板。
struct ZeehoDiagnosticPage: Equatable {
    var title = ""
    var subtitle = ""
    var left: [ZeehoDiagnosticPhaseView] = []
    var right: [ZeehoDiagnosticPhaseView] = []
    var currentStepID: String?
    var currentHint = ""
    var progressText = ""
    var comboBoard: ZeehoComboBoard?
    var footer = ""
}

/// 黑底诊断页渲染器。只在 ZeehoOutput 的输出队列调用。
final class ZeehoDiagnosticCanvas {
    private var pools: [String: CVPixelBufferPool] = [:]
    private var fonts: [String: CTFont] = [:]
    private var cachedPage: ZeehoDiagnosticPage?
    private var cachedBuffer: CVPixelBuffer?
    private var cachedSecond = -1
    private var cachedFlowTick = -1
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

    /// 页面内容不变时按秒复用同一帧，避免反复重画两列文字。
    /// 1.5.90：进度条高光按 8 Hz 推进，缓存键必须带上这个 tick，否则动画会被「按秒缓存」卡成 1 帧/秒。
    func render(_ page: ZeehoDiagnosticPage, width: Int, height: Int) -> CVPixelBuffer? {
        guard width > 0, height > 0 else { return nil }
        let second = Int(Date().timeIntervalSince1970)
        let flowTick = Int(ProcessInfo.processInfo.systemUptime * 8)
        if let cached = cachedBuffer, cachedPage == page, cachedSecond == second,
           cachedFlowTick == flowTick,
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
        cachedFlowTick = flowTick
        return buffer
    }

    private func draw(_ page: ZeehoDiagnosticPage, in context: CGContext, size: CGSize) {
        let width = size.width
        let height = size.height
        let margin = max(12, width * 0.04)
        context.setFillColor(CGColor(red: 0.031, green: 0.043, blue: 0.078, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))

        let titleSize = max(20, height * 0.065)
        let subSize = max(11, height * 0.036)
        let phaseSize = max(12, height * 0.042)
        let lineSize = max(13, height * 0.049)
        let footSize = max(9, height * 0.03)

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
                     size: lineSize, bold: true,
                     color: CGColor(red: 0.4, green: 0.82, blue: 1, alpha: 1), alignRight: true)
        }

        let top = height - margin - titleSize - subSize * 1.8 - phaseSize * 1.7
        let bottom = margin + footSize * 3.2
        if let board = page.comboBoard {
            drawComboBoard(board, x: margin, width: width - margin * 2,
                           top: top, bottom: bottom, lineSize: lineSize, context: context)
        } else {
            // 单列滚动：所有阶段合成一列，按当前步骤自动翻页。
            drawColumn(page.left + page.right, currentID: page.currentStepID, x: margin, width: width - margin * 2,
                       top: top, bottom: bottom, context: context, lineSize: lineSize, phaseSize: phaseSize)
        }

        // 1.5.90：底部进度条改为「高光流动」，不再按完成比例填充（完成度由右上角 N/M 文字表达）。
        let barY = margin + footSize * 1.6
        let barWidth = width - margin * 2
        let track = CGRect(x: margin, y: barY, width: barWidth, height: 4)
        context.setFillColor(CGColor(red: 0.16, green: 0.18, blue: 0.23, alpha: 1))
        context.fill(track)
        let phase = CGFloat(ProcessInfo.processInfo.systemUptime.truncatingRemainder(dividingBy: 1.6) / 1.6)
        let glowWidth = max(8, barWidth * 0.3)
        let glowRect = CGRect(x: margin + (barWidth + glowWidth) * phase - glowWidth,
                              y: barY, width: glowWidth, height: 4).intersection(track)
        if !glowRect.isNull, glowRect.width > 0.5 {
            context.setFillColor(CGColor(red: 0.31, green: 0.72, blue: 1, alpha: 1))
            context.fill(glowRect)
        }
        let hint = page.currentHint.isEmpty ? page.footer : page.currentHint
        if !hint.isEmpty {
            drawText(hint, in: context, x: margin, y: margin, maxWidth: width - margin * 2,
                     size: footSize, bold: false,
                     color: CGColor(red: 0.55, green: 0.62, blue: 0.72, alpha: 1))
        }
    }

    private func drawComboBoard(_ board: ZeehoComboBoard, x: CGFloat, width: CGFloat,
                                top: CGFloat, bottom: CGFloat, lineSize: CGFloat, context: CGContext) {
        let cols = 3, rows = 3
        let gap = lineSize * 0.45
        let cellW = (width - gap * 2) / 3
        let cellH = (top - bottom - gap * 2) / 3
        for index in 0..<(cols * rows) {
            let row = index / cols
            let col = index % cols
            let rect = CGRect(x: x + CGFloat(col) * (cellW + gap),
                              y: bottom + CGFloat(rows - 1 - row) * (cellH + gap),
                              width: cellW, height: cellH)
            let cell = board.cells.indices.contains(index) ? board.cells[index] : ZeehoComboCell()
            let isCurrent = index == board.currentIndex
            let color: CGColor
            switch cell.level {
            case .ok: color = CGColor(red: 0.3, green: 0.82, blue: 0.52, alpha: 1)
            case .fail: color = CGColor(red: 1, green: 0.38, blue: 0.34, alpha: 1)
            case .running: color = CGColor(red: 0.42, green: 0.72, blue: 1, alpha: 1)
            case .warn: color = CGColor(red: 1, green: 0.65, blue: 0.2, alpha: 1)
            default: color = CGColor(red: 0.45, green: 0.5, blue: 0.58, alpha: 1)
            }
            context.setFillColor(CGColor(red: 0.06, green: 0.08, blue: 0.12, alpha: 1))
            let path = CGPath(roundedRect: rect, cornerWidth: 8, cornerHeight: 8, transform: nil)
            context.addPath(path); context.fillPath()
            if isCurrent {
                context.setStrokeColor(color)
                context.setLineWidth(2)
                context.addPath(path); context.strokePath()
            }
            drawText(cell.title, in: context, x: rect.minX + 10,
                     y: rect.maxY - lineSize * 1.15, maxWidth: cellW - 20,
                     size: lineSize * 0.68, bold: true,
                     color: isCurrent ? color : CGColor(red: 0.85, green: 0.88, blue: 0.93, alpha: 1))
            drawText(cell.size, in: context, x: rect.minX + 10,
                     y: rect.midY, maxWidth: cellW - 20,
                     size: lineSize * 0.62, bold: false,
                     color: CGColor(red: 0.6, green: 0.66, blue: 0.74, alpha: 1))
            drawText(cell.result, in: context, x: rect.minX + 10,
                     y: rect.minY + lineSize * 0.65, maxWidth: cellW - 20,
                     size: lineSize * 0.68, bold: true, color: color)
        }
    }

    private func drawColumn(_ phases: [ZeehoDiagnosticPhaseView], currentID: String?, x: CGFloat, width: CGFloat,
                            top: CGFloat, bottom: CGFloat, context: CGContext,
                            lineSize: CGFloat, phaseSize: CGFloat) {
        // 把阶段标题和步骤展开成行，才能按当前步骤自动翻页。
        var rows: [(isPhase: Bool, text: String, step: ZeehoDiagnosticStepView?, height: CGFloat)] = []
        for phase in phases {
            rows.append((true, phase.title, nil, phaseSize * 1.7))
            for step in phase.steps {
                rows.append((false, step.text, step, lineSize * 1.55))
            }
        }
        guard !rows.isEmpty else { return }

        var start = 0
        if let currentID, let currentIndex = rows.firstIndex(where: { $0.step?.id == currentID }) {
            // 当前步骤锚定在可视区中部（往前让 2 行），保证它一定在窗口内、不被顶到顶部。
            start = max(0, currentIndex - 2)
        }

        var y = top
        var index = start
        while index < rows.count {
            let row = rows[index]
            if y - row.height < bottom - 0.5 { break }
            if row.isPhase {
                drawText(row.text, in: context, x: x, y: y - phaseSize,
                         maxWidth: width, size: phaseSize, bold: true,
                         color: CGColor(red: 0.6, green: 0.66, blue: 0.75, alpha: 1))
            } else if let step = row.step {
                drawStep(step, currentID: currentID, x: x, width: width,
                         y: y - lineSize, lineSize: lineSize, context: context)
            }
            y -= row.height
            index += 1
        }

        if start > 0 {
            drawText("↑", in: context, x: x + width / 2, y: top + phaseSize * 0.4,
                     maxWidth: 30, size: phaseSize * 0.8, bold: true,
                     color: CGColor(red: 0.45, green: 0.5, blue: 0.6, alpha: 1))
        }
        if index < rows.count {
            drawText("…", in: context, x: x + width / 2, y: bottom + phaseSize * 0.6,
                     maxWidth: 30, size: phaseSize * 0.9, bold: true,
                     color: CGColor(red: 0.45, green: 0.5, blue: 0.6, alpha: 1))
        }
    }

    private func drawStep(_ step: ZeehoDiagnosticStepView, currentID: String?, x: CGFloat, width: CGFloat,
                          y: CGFloat, lineSize: CGFloat, context: CGContext) {
        let isCurrent = step.id == currentID
        let color = Self.color(for: step.level, current: isCurrent)
        let numberColor = isCurrent ? color : CGColor(red: 0.45, green: 0.48, blue: 0.55, alpha: 1)
        drawText("\(step.number)", in: context, x: x, y: y,
                 maxWidth: lineSize * 1.2, size: lineSize * 0.8, bold: isCurrent,
                 color: numberColor)
        let mark: String
        switch step.level {
        case .ok: mark = "✓"
        case .warn: mark = "!"
        case .fail: mark = "✗"
        case .info: mark = "i"
        case .running: mark = "…"
        case .pending: mark = ""
        }
        let titleX = x + lineSize * 1.35
        let markWidth = lineSize * 0.9
        if !mark.isEmpty {
            drawText(mark, in: context, x: x + width - markWidth, y: y,
                     maxWidth: markWidth, size: lineSize * 0.9, bold: true,
                     color: color, alignRight: true)
        }
        let detailWidth = width * 0.32
        drawText(step.text, in: context, x: titleX, y: y,
                 maxWidth: width - (titleX - x) - detailWidth - markWidth - 10,
                 size: lineSize, bold: isCurrent, color: color)
        if !step.detail.isEmpty {
            drawText(step.detail, in: context, x: x + width - markWidth - detailWidth, y: y,
                     maxWidth: detailWidth, size: lineSize * 0.78, bold: false,
                     color: CGColor(red: 0.66, green: 0.7, blue: 0.77, alpha: 1), alignRight: true)
        }
    }

    private static func color(for level: ZeehoDiagnosticLine.Level, current: Bool) -> CGColor {
        if current { return CGColor(red: 0.35, green: 0.8, blue: 1, alpha: 1) }
        switch level {
        case .ok: return CGColor(red: 0.36, green: 0.86, blue: 0.45, alpha: 1)
        case .fail: return CGColor(red: 1, green: 0.38, blue: 0.38, alpha: 1)
        case .warn: return CGColor(red: 1, green: 0.68, blue: 0.24, alpha: 1)
        case .running: return CGColor(red: 0.4, green: 0.82, blue: 1, alpha: 1)
        case .info: return CGColor(red: 0.65, green: 0.7, blue: 0.78, alpha: 1)
        case .pending: return CGColor(red: 0.55, green: 0.58, blue: 0.64, alpha: 1)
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
}
