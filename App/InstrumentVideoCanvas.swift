import CoreImage
import CoreText
import CoreVideo
import Darwin
import Foundation
import ImageIO
import UIKit

/// 1.6.13：与系统内存压力口径一致的进程物理内存采样；失败时不报数。
enum ProjectionMemory {
    static func footprintMiB() -> Int? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Int(info.phys_footprint / 1_048_576)
    }
}

/// 1.6.19：AE6 Pro 持续高内存判断；只决定何时清理可重建缓存。
struct AE6CachePressure {
    private var previousHigh: TimeInterval?
    private var lastTrim = -Double.infinity

    mutating func shouldTrim(footprintMiB: Int?, now: TimeInterval) -> Bool {
        guard let footprintMiB, footprintMiB >= 1200, now - lastTrim >= 90 else {
            previousHigh = nil
            return false
        }
        guard let previousHigh, now - previousHigh <= 25 else {
            self.previousHigh = now
            return false
        }
        guard now - previousHigh >= 9 else { return false }
        recordTrim(at: now)
        return true
    }

    mutating func recordTrim(at now: TimeInterval) {
        previousHigh = nil
        lastTrim = now
    }
}

/// Shared canvas for Ninebot JPEG and Ninebot/ZEEHO H.264 outputs. Used only on the output queue.
final class InstrumentVideoCanvas {
    private var bmsOverlay: CIImage?
    private var bmsConfiguration = ANTBMSCardConfiguration()
    private var compositor: CIContext?
    /// 上游 1.0.8：缓存颜色空间，避免每帧创建。
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var cachedJPEG: Data?
    private var cachedBounds: CGRect?

    /// 1.6.13：只清可重建缓存；保留电池卡片、当前帧和画面布局。
    func discardRenderCaches() {
        cachedJPEG = nil
        cachedBounds = nil
        pools.removeAll()
        compositor?.clearCaches()
        compositor = nil
    }

    private func ensureCompositor() -> CIContext {
        if let compositor { return compositor }
        let created = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
        compositor = created
        return created
    }

    func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
        bmsOverlay = image.map { CIImage(cgImage: $0) }
        bmsConfiguration = configuration
        cachedJPEG = nil
    }

    func jpeg(_ image: CVPixelBuffer, in bounds: CGRect, refresh: Bool) -> Data? {
        autoreleasepool { () -> Data? in
            if refresh || cachedJPEG == nil || cachedBounds != bounds {
                cachedJPEG = ensureCompositor().jpegRepresentation(of: fittedCanvas(image, in: bounds),
                    colorSpace: colorSpace,
                    options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.8])
                cachedBounds = bounds
            }
            return cachedJPEG
        }
    }

    private enum CanvasError: LocalizedError {
        case allocation(CVReturn)
        var errorDescription: String? {
            switch self { case .allocation(let status): "无法分配仪表缩放画面（\(status)）" }
        }
    }

    private var pools: [String: CVPixelBufferPool] = [:]

    /// 复用像素缓冲：每帧 CVPixelBufferCreate 会造成 40+ MB/s 的 IOSurface 分配 churn，
    /// 长时间投屏会堆到几 GB 并被系统按 jetsam 杀掉（见 JetsamEvent 实证）。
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

    func fittedImage(_ image: CVPixelBuffer, width: Int, height: Int) throws -> CVPixelBuffer {
        if bmsOverlay == nil, CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height { return image }
        var buffer: CVPixelBuffer?
        if let pool = pool(width: width, height: height) {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        }
        if buffer == nil {
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        }
        guard let buffer else { throw CanvasError.allocation(kCVReturnError) }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        autoreleasepool {
            ensureCompositor().render(fittedCanvas(image, in: bounds), to: buffer, bounds: bounds, colorSpace: colorSpace)
        }
        return buffer
    }

    func fittedCanvas(_ image: CVPixelBuffer, in bounds: CGRect) -> CIImage {
        let source = CIImage(cvPixelBuffer: image)
        let scale = min(bounds.width / source.extent.width, bounds.height / source.extent.height)
        let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let positioned = scaled.transformed(by: CGAffineTransform(
            translationX: (bounds.width - scaled.extent.width) / 2,
            y: (bounds.height - scaled.extent.height) / 2))
        let canvas = positioned.composited(over: CIImage(color: .black)).cropped(to: bounds)
        guard let bmsOverlay else { return canvas }
        return BMSVideoCompositor.composite(bmsOverlay, configuration: bmsConfiguration,
                                            over: canvas, in: bounds)
    }
}

/// 「测试投屏」用的画面：彩条 + 时间 + 尺寸/帧率，并明确标注「CarWithin 测试画面」。
/// 只用于测试投屏，不参与 CarPlay 转发。
///
/// 全部用 CoreGraphics / CoreText 绘制：这个函数在**输出队列（后台线程）**调用，
/// UIKit 的 UIGraphicsImageRenderer 要求主线程，会在后台崩溃（实测闪退），所以不能用。
final class TestPatternCanvas {
    private var pools: [String: CVPixelBufferPool] = [:]
    /// 上游 1.0.8：缓存颜色空间，避免每帧创建。
    private static let colorSpace = CGColorSpaceCreateDeviceRGB()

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

    /// 生成一帧测试画面（尺寸以仪表上报为准）。可在任意线程调用。
    /// - Parameter label: 第 N 组 · 新协议 H.264；多组遍历时画在第二行，单组测试可不传。
    func render(width: Int, height: Int, fps: Int, label: String? = nil, sizeText: String? = nil) -> CVPixelBuffer? {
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
        draw(in: context, size: CGSize(width: width, height: height), fps: fps, label: label, sizeText: sizeText)
        return buffer
    }

    private func draw(in context: CGContext, size: CGSize, fps: Int, label: String?, sizeText: String?) {
        let width = size.width, height = size.height
        let sizeLabel = sizeText ?? "\(Int(width))×\(Int(height))"
        context.setFillColor(CGColor(red: 0.06, green: 0.07, blue: 0.10, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        let bars: [CGColor] = [
            CGColor(red: 1, green: 1, blue: 1, alpha: 1),
            CGColor(red: 1, green: 1, blue: 0, alpha: 1),
            CGColor(red: 0, green: 1, blue: 1, alpha: 1),
            CGColor(red: 0, green: 1, blue: 0, alpha: 1),
            CGColor(red: 1, green: 0, blue: 1, alpha: 1),
            CGColor(red: 1, green: 0, blue: 0, alpha: 1),
            CGColor(red: 0, green: 0, blue: 1, alpha: 1)
        ]
        let barWidth = width / CGFloat(bars.count)
        let barHeight = height * 0.42
        for (index, color) in bars.enumerated() {
            context.setFillColor(color)
            context.fill(CGRect(x: CGFloat(index) * barWidth, y: 0, width: barWidth + 1, height: barHeight))
        }
        // 动态扫描线：每 3 秒横移一条亮线，肉眼能确认是活流（不是静态图）。
        let uptime = ProcessInfo.processInfo.systemUptime
        let scanX = CGFloat(uptime.truncatingRemainder(dividingBy: 3.0) / 3.0) * width
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))
        context.fill(CGRect(x: scanX - 3, y: 0, width: 6, height: barHeight))
        // 画面完整性测试卡：网格 + 编号，肉眼核对花屏/丢边/黑块。
        let cols = 8, rows = 4
        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.28))
        context.setLineWidth(1)
        for c in 1..<cols {
            let x = CGFloat(c) * width / CGFloat(cols)
            context.move(to: CGPoint(x: x, y: 0))
            context.addLine(to: CGPoint(x: x, y: height))
            context.strokePath()
        }
        for r in 1..<rows {
            let y = CGFloat(r) * height / CGFloat(rows)
            context.move(to: CGPoint(x: 0, y: y))
            context.addLine(to: CGPoint(x: width, y: y))
            context.strokePath()
        }
        for r in 0..<rows {
            for c in 0..<cols {
                drawText("\(r * cols + c + 1)", in: context,
                         centerX: (CGFloat(c) + 0.5) * width / CGFloat(cols),
                         y: (CGFloat(r) + 0.5) * height / CGFloat(rows) + height * 0.01,
                         size: max(9, width / 60), bold: false,
                         color: CGColor(red: 0.9, green: 0.9, blue: 0.9, alpha: 0.5))
            }
        }
        let titleSize = max(14, width / 24)
        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let grey = CGColor(red: 0.85, green: 0.85, blue: 0.85, alpha: 1)
        let dim = CGColor(red: 0.6, green: 0.6, blue: 0.6, alpha: 1)
        if let label, !label.isEmpty {
            // 多组遍历：明确写出「第 N 组 · 协议组合」，用户一眼能对上汇总表。
            let accent = CGColor(red: 1, green: 0.84, blue: 0.2, alpha: 1)
            drawText("CarWithin 测试画面", in: context, centerX: width / 2, y: barHeight + height * 0.06,
                     size: titleSize, bold: true, color: white)
            drawText(label, in: context, centerX: width / 2, y: barHeight + height * 0.18,
                     size: titleSize * 0.9, bold: true, color: accent)
            drawText("\(sizeLabel) · 目标 \(fps) FPS", in: context, centerX: width / 2,
                     y: barHeight + height * 0.30, size: titleSize * 0.8, bold: false, color: grey)
            drawText(Self.liveClock(), in: context, centerX: width / 2,
                     y: barHeight + height * 0.42, size: titleSize * 1.15, bold: true, color: white)
            drawText("看到这个画面说明连接与尺寸协商正常", in: context, centerX: width / 2,
                     y: barHeight + height * 0.55, size: titleSize * 0.62, bold: false, color: dim)
            return
        }
        drawText("CarWithin 测试画面", in: context, centerX: width / 2, y: barHeight + height * 0.10,
                 size: titleSize, bold: true, color: white)
        drawText("\(sizeLabel) · 目标 \(fps) FPS", in: context, centerX: width / 2,
                 y: barHeight + height * 0.28, size: titleSize * 0.8, bold: false, color: grey)
        drawText(Self.liveClock(), in: context, centerX: width / 2,
                 y: barHeight + height * 0.40, size: titleSize * 1.2, bold: true, color: white)
        drawText("看到这个画面说明连接与尺寸协商正常", in: context, centerX: width / 2,
                 y: barHeight + height * 0.54, size: titleSize * 0.62, bold: false, color: dim)
    }

    /// 毫秒级时钟（基于开机时长）：每帧都在变，肉眼可确认画面是活的。
    private static func liveClock() -> String {
        let uptime = ProcessInfo.processInfo.systemUptime
        let total = Int(uptime)
        let ms = Int((uptime - Double(total)) * 1000)
        return String(format: "%02d:%02d:%02d.%03d", total / 3600, (total % 3600) / 60, total % 60, ms)
    }

    private func drawText(_ text: String, in context: CGContext, centerX: CGFloat, y: CGFloat,
                          size: CGFloat, bold: Bool, color: CGColor) {
        let fontName = bold ? "Helvetica-Bold" : "Helvetica"
        let font = CTFontCreateWithName(fontName as CFString, size, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            kCTFontAttributeName as NSAttributedString.Key: font,
            kCTForegroundColorAttributeName as NSAttributedString.Key: color
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        context.textPosition = CGPoint(x: centerX - bounds.width / 2, y: y)
        CTLineDraw(line, context)
    }
}
