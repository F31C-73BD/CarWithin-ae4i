import CoreImage
import UIKit

private final class BMSOverlayImageView: UIImageView {
    var configuration = ANTBMSCardConfiguration() { didSet { setNeedsLayout() } }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let surface = superview, let image = image?.cgImage else { return }
        frame = configuration.overlayFrame(in: surface.bounds,
                                           imageSize: CGSize(width: image.width, height: image.height))
    }
}

/// Renders a small, noninteractive telemetry panel once per changed text. The
/// same bitmap is shown locally and composited into supported instrument video.
final class BMSOverlayPresenter {
    private let imageView = BMSOverlayImageView()
    private var cachedText: String?
    private var cachedImage: CGImage?
    private var cachedConfiguration: ANTBMSCardConfiguration?
    var onImage: ((CGImage?, ANTBMSCardConfiguration) -> Void)?

    func attach(to surface: UIView) {
        imageView.isUserInteractionEnabled = false
        imageView.isAccessibilityElement = true
        imageView.accessibilityLabel = "电池实时信息"
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = true
        imageView.isHidden = true
        surface.addSubview(imageView)
        cachedConfiguration = nil
    }

    func update(enabled: Bool, reading: ANTBMSReading?, status: String,
                configuration: ANTBMSCardConfiguration) {
        guard enabled else {
            let wasVisible = !imageView.isHidden
            imageView.isHidden = true
            cachedText = nil; cachedImage = nil; cachedConfiguration = nil
            if wasVisible { onImage?(nil, configuration) }
            return
        }
        let text: String
        if let reading {
            text = configuration.lines(for: reading).joined(separator: "\n")
        } else {
            text = "BMS · 无实时数据\n" + (status.contains("过期") || status.contains("断开") || status.contains("重连")
                ? "连接失联，等待恢复" : "等待电池数据")
        }
        let changed = text != cachedText || cachedConfiguration != configuration || imageView.isHidden
        if changed {
            cachedImage = Self.render(reading, status: status, text: text, configuration: configuration)
            imageView.image = cachedImage.map { UIImage(cgImage: $0) }
            imageView.accessibilityValue = text.replacingOccurrences(of: "\n", with: "，")
        }
        cachedText = text; cachedConfiguration = configuration
        imageView.configuration = configuration
        imageView.isHidden = false
        if let surface = imageView.superview, let size = cachedImage.map({ CGSize(width: $0.width, height: $0.height) }) {
            imageView.frame = configuration.overlayFrame(in: surface.bounds, imageSize: size)
        }
        imageView.setNeedsLayout()
        if changed { onImage?(cachedImage, configuration) }
    }

    /// Used by settings only. A sample reading must never enter the live overlay.
    static func preview(_ reading: ANTBMSReading, configuration: ANTBMSCardConfiguration) -> CGImage? {
        let text = configuration.lines(for: reading).joined(separator: "\n")
        return render(reading, status: "", text: text, configuration: configuration)
    }

    private static func render(_ reading: ANTBMSReading?, status: String, text: String,
                               configuration: ANTBMSCardConfiguration) -> CGImage? {
        if configuration.style == .vertical {
            return renderVertical(reading, status: status, configuration: configuration)
        }
        return renderClassic(text, alarm: reading?.hasAlarm == true, background: configuration.background)
    }

    private static func renderClassic(_ text: String, alarm: Bool,
                                      background: ANTBMSCardConfiguration.Background) -> CGImage? {
        let lineCount = min(2, text.components(separatedBy: "\n").count)
        let size = CGSize(width: 640, height: lineCount == 1 ? 72 : 122)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIColor.black.withAlphaComponent(background.opacity).setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 16).fill()
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            let color: UIColor = alarm ? .systemOrange : .white
            for (index, line) in text.components(separatedBy: "\n").prefix(2).enumerated() {
                let baseFont = UIFont.monospacedDigitSystemFont(ofSize: 36, weight: .semibold)
                let width = (line as NSString).size(withAttributes: [.font: baseFont]).width
                let font = UIFont.monospacedDigitSystemFont(ofSize: min(36, max(18, 36 * 604 / max(1, width))), weight: .semibold)
                (line as NSString).draw(in: CGRect(x: 18, y: CGFloat(12 + index * 50), width: 604, height: 48), withAttributes: [
                    .font: font, .foregroundColor: color, .paragraphStyle: paragraph
                ])
            }
        }.cgImage
    }

    /// 1.6.16：竖版卡片第一项最大，其余字段向下逐行排列；本体宽 320，方便贴近窄边。
    private static func renderVertical(_ reading: ANTBMSReading?, status: String,
                                       configuration: ANTBMSCardConfiguration) -> CGImage? {
        let hasReading = reading != nil
        let size = CGSize(width: 320, height: hasReading ? 396 : 128)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIColor.black.withAlphaComponent(configuration.background.opacity).setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 22).fill()
            let white = UIColor.white
            let muted = UIColor.white.withAlphaComponent(0.72)
            let accent: UIColor = reading?.hasAlarm == true
                ? .systemOrange : UIColor(red: 0.36, green: 0.94, blue: 0.86, alpha: 1)

            func draw(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat,
                      fontSize: CGFloat, weight: UIFont.Weight, color: UIColor, alignment: NSTextAlignment) {
                let baseFont = UIFont.monospacedDigitSystemFont(ofSize: fontSize, weight: weight)
                let baseWidth = (text as NSString).size(withAttributes: [.font: baseFont]).width
                let scale = min(1, width / max(1, baseWidth))
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = alignment
                paragraph.lineBreakMode = .byTruncatingTail
                (text as NSString).draw(in: CGRect(x: x, y: y, width: width, height: height), withAttributes: [
                    .font: baseFont.withSize(max(8, fontSize * scale)),
                    .foregroundColor: color, .paragraphStyle: paragraph
                ])
            }

            guard let reading, let primary = configuration.fields.first else {
                draw("电池 · 无实时数据", x: 18, y: 18, width: 284, height: 36,
                     fontSize: 28, weight: .semibold, color: white, alignment: .center)
                let hint = (status.contains("过期") || status.contains("断开") || status.contains("重连"))
                    ? "连接失联，等待恢复" : "等待电池数据"
                draw(hint, x: 18, y: 64, width: 284, height: 34,
                     fontSize: 24, weight: .regular, color: muted, alignment: .center)
                return
            }

            let others = configuration.fields.dropFirst()
            let header: CGFloat = others.isEmpty ? 396 : others.count <= 3 ? 150 : 112
            draw(primary.title, x: 18, y: header * 0.18, width: 154, height: header * 0.26,
                 fontSize: 24, weight: .semibold, color: muted, alignment: .left)
            draw(reading.hasAlarm ? "告警" : reading.family.shortName,
                 x: 180, y: header * 0.18, width: 122, height: header * 0.26,
                 fontSize: 24, weight: .semibold, color: reading.hasAlarm ? accent : muted, alignment: .right)
            draw(verticalValue(primary, reading), x: 18, y: header * 0.36, width: 284, height: header * 0.48,
                 fontSize: min(94, header * 0.64), weight: .bold, color: accent, alignment: .center)
            guard !others.isEmpty else { return }

            let row = (384 - header) / CGFloat(others.count)
            for (index, field) in others.enumerated() {
                let top = header + CGFloat(index) * row
                UIColor.white.withAlphaComponent(index == 0 ? 0.38 : 0.17).setFill()
                UIBezierPath(rect: CGRect(x: 18, y: top, width: 284, height: 1.5)).fill()
                draw(verticalTitle(field), x: 18, y: top + row * 0.25, width: 90, height: row * 0.5,
                     fontSize: min(27, row * 0.58), weight: .medium, color: muted, alignment: .left)
                draw(verticalValue(field, reading), x: 112, y: top + row * 0.19, width: 190, height: row * 0.62,
                     fontSize: min(38, row * 0.68), weight: .semibold, color: white, alignment: .right)
            }
        }.cgImage
    }

    private static func verticalTitle(_ field: ANTBMSCardConfiguration.Field) -> String {
        switch field {
        case .temperature: "最高温"
        case .cellDelta: "压差"
        default: field.title
        }
    }

    private static func verticalValue(_ field: ANTBMSCardConfiguration.Field, _ reading: ANTBMSReading) -> String {
        let text = field.text(reading)
        return field == .cellDelta ? text.replacingOccurrences(of: "压差 ", with: "") : text
    }
}

/// Uses the negotiated output bounds for every supported instrument size.
enum BMSVideoCompositor {
    static func composite(_ overlay: CIImage?, configuration: ANTBMSCardConfiguration,
                          over canvas: CIImage, in bounds: CGRect) -> CIImage {
        guard let overlay else { return canvas }
        let frame = configuration.overlayFrame(in: bounds, imageSize: overlay.extent.size)
        guard frame.width > 0, frame.height > 0 else { return canvas }
        let normalized = overlay.transformed(by: CGAffineTransform(
            translationX: -overlay.extent.minX, y: -overlay.extent.minY))
        let scaled = normalized.transformed(by: CGAffineTransform(
            scaleX: frame.width / overlay.extent.width, y: frame.height / overlay.extent.height))
        let positioned = scaled.transformed(by: CGAffineTransform(
            translationX: frame.minX, y: bounds.maxY - (frame.maxY - bounds.minY)))
        return positioned.composited(over: canvas).cropped(to: bounds)
    }
}
