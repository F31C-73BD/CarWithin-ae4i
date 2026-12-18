import UIKit
import Foundation

/// 从 ReceiverViewController.swift 拆出（1.5.64 纯搬家，未改逻辑）。
/// 极核车型目录与诊断上传地址。
enum ZeehoModelCatalog {
    struct Series {
        let title: String
        let variants: [String]
    }

    /// 用户可选的彩屏仪表车型；没有实测分辨率的先走自适应。
    static let series: [Series] = [
        .init(title: "AE8", variants: ["AE8 S+ MY25", "AE8 S+ MY24"]),
        .init(title: "AE7", variants: ["AE7", "AE7 Pro"]),
        .init(title: "AE6", variants: ["AE6 Pro", "AE6", "AE6 Ultra"]),
        .init(title: "AE5", variants: ["AE5i", "AE5i Pro"]),
        .init(title: "AE4", variants: ["AE4i Pro+", "AE4i Pro", "AE4i", "AE4", "AE4 SE", "AE4 SE+", "AE4 Pro", "AE4 MAX", "AE4 MAX2", "AE4 MY25"]),
        .init(title: "AE3", variants: ["AE3", "AE3 Pro"]),
        .init(title: "AE2", variants: ["AE2", "AE2 Pro"]),
        .init(title: "EZ", variants: ["EZ3"])
    ]

    static var allVariants: [String] {
        series.flatMap(\.variants)
    }

    static func display(_ variant: String) -> String {
        "极核 " + variant
    }

    static func seriesTitle(for variant: String) -> String? {
        series.first { $0.variants.contains(variant) }?.title
    }

    // 上传服务器（百度云 106.13.205.116）
    static let uploadURL = URL(string: "http://106.13.205.116:8787/upload")!
    static let uploadToken = "cwx7z5zokjda1yqr4o9g96infutsnmcy"
}

// MARK: - 最小 ZIP 写入（store，不压缩）
