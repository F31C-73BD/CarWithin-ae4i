import CoreImage
import CoreText
import CoreVideo
import Foundation
import ImageIO
import UIKit

/// Shared canvas for Ninebot JPEG and Ninebot/ZEEHO H.264 outputs. Used only on the output queue.
final class InstrumentVideoCanvas {
    private var bmsOverlay: CIImage?
    private var bmsConfiguration = ANTBMSCardConfiguration()
    private lazy var compositor = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
    /// 上游 1.0.8：缓存颜色空间，避免每帧创建。
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var cachedJPEG: Data?
    private var cachedBounds: CGRect?

    func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
        bmsOverlay = image.map { CIImage(cgImage: $0) }
        bmsConfiguration = configuration
        cachedJPEG = nil
    }

    func jpeg(_ image: CVPixelBuffer, in bounds: CGRect, refresh: Bool) -> Data? {
        autoreleasepool { () -> Data? in
            if refresh || cachedJPEG == nil || cachedBounds != bounds {
                cachedJPEG = compositor.jpegRepresentation(of: fittedCanvas(image, in: bounds),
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
            compositor.render(fittedCanvas(image, in: bounds), to: buffer, bounds: bounds, colorSpace: colorSpace)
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
        let overlayWidth = bounds.width * CGFloat(bmsConfiguration.size.widthFraction)
        let factor = overlayWidth / bmsOverlay.extent.width
        let scaledOverlay = bmsOverlay.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
        let margin = max(6, bounds.width * 0.007)
        let overlay = scaledOverlay.transformed(by: CGAffineTransform(
            translationX: bmsConfiguration.position.isAtRight ? bounds.maxX - margin - scaledOverlay.extent.width : margin,
            y: bmsConfiguration.position.isAtTop ? bounds.maxY - margin - scaledOverlay.extent.height : margin))
        return overlay.composited(over: canvas).cropped(to: bounds)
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

    /// 生成一帧测试画面（尺寸以仪表上报为准）。可在任意线程调用。
    /// - Parameter label: 第 N 组 · 新栈 H.264；多组遍历时画在第二行，单组测试可不传。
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
        if let label, let progress = Self.comboProgress(label) {
            drawComboBoard(in: context, size: size, fps: fps, label: label, progress: progress)
            return
        }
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
            drawText(Self.clock.string(from: Date()), in: context, centerX: width / 2,
                     y: barHeight + height * 0.42, size: titleSize * 1.15, bold: true, color: white)
            drawText("看到这个画面说明连接与尺寸协商正常", in: context, centerX: width / 2,
                     y: barHeight + height * 0.55, size: titleSize * 0.62, bold: false, color: dim)
            return
        }
        drawText("CarWithin 测试画面", in: context, centerX: width / 2, y: barHeight + height * 0.10,
                 size: titleSize, bold: true, color: white)
        drawText("\(sizeLabel) · 目标 \(fps) FPS", in: context, centerX: width / 2,
                 y: barHeight + height * 0.28, size: titleSize * 0.8, bold: false, color: grey)
        drawText(Self.clock.string(from: Date()), in: context, centerX: width / 2,
                 y: barHeight + height * 0.40, size: titleSize * 1.2, bold: true, color: white)
        drawText("看到这个画面说明连接与尺寸协商正常", in: context, centerX: width / 2,
                 y: barHeight + height * 0.54, size: titleSize * 0.62, bold: false, color: dim)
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

    private static func comboProgress(_ label: String) -> (round: Int, rounds: Int, group: Int, groups: Int)? {
        let pattern = "第\\s*(\\d+)\\s*/\\s*(\\d+)\\s*轮.*?第\\s*(\\d+)\\s*/\\s*(\\d+)\\s*组"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(label.startIndex..., in: label)
        guard let match = regex.firstMatch(in: label, range: range), match.numberOfRanges == 5 else { return nil }
        let ns = label as NSString
        func value(_ index: Int) -> Int { Int(ns.substring(with: match.range(at: index))) ?? 0 }
        return (value(1), value(2), value(3), value(4))
    }

    private func drawComboBoard(in context: CGContext, size: CGSize, fps: Int, label: String,
                                progress: (round: Int, rounds: Int, group: Int, groups: Int)) {
        let width = size.width, height = size.height
        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let grey = CGColor(red: 0.7, green: 0.75, blue: 0.82, alpha: 1)
        let green = CGColor(red: 0.2, green: 0.78, blue: 0.48, alpha: 1)
        let yellow = CGColor(red: 1, green: 0.78, blue: 0.2, alpha: 1)
        let dim = CGColor(red: 0.18, green: 0.21, blue: 0.28, alpha: 1)
        let titleSize = max(14, width / 26)
        drawText("CarWithin 组合检测", in: context, centerX: width / 2, y: height * 0.84,
                 size: titleSize, bold: true, color: white)
        let combo = label.components(separatedBy: "·").last?.trimmingCharacters(in: .whitespaces) ?? label
        drawText(combo, in: context, centerX: width / 2, y: height * 0.76,
                 size: titleSize * 0.72, bold: true, color: yellow)

        let cols = max(1, progress.groups)
        let rows = max(1, progress.rounds)
        let gridW = width * 0.78
        let gridH = height * 0.46
        let x0 = (width - gridW) / 2
        let y0 = height * 0.18
        let cellW = gridW / CGFloat(cols)
        let cellH = gridH / CGFloat(rows)
        let current = (progress.round - 1) * cols + (progress.group - 1)
        for row in 0..<rows {
            for col in 0..<cols {
                let index = row * cols + col
                let rect = CGRect(x: x0 + CGFloat(col) * cellW + 4,
                                  y: y0 + CGFloat(rows - 1 - row) * cellH + 4,
                                  width: cellW - 8, height: cellH - 8)
                context.setFillColor(index < current ? green : (index == current ? yellow : dim))
                context.fill(rect)
                drawText("G\(col + 1) R\(row + 1)", in: context, centerX: rect.midX, y: rect.midY - cellH * 0.12,
                         size: max(9, cellH * 0.24), bold: true,
                         color: CGColor(red: 0.04, green: 0.05, blue: 0.08, alpha: 1))
            }
        }
        drawText("第 \(progress.group)/\(progress.groups) 组 · 第 \(progress.round)/\(progress.rounds) 轮 · 目标 \(fps) FPS",
                 in: context, centerX: width / 2, y: height * 0.08,
                 size: titleSize * 0.62, bold: true, color: grey)
    }
}
