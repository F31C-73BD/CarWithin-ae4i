import Foundation

/// 从 ReceiverViewController.swift 拆出（1.5.64 纯搬家，未改逻辑）。
/// 更新清单解析与版本记录条目。
struct CarWithinRelease {
    let version: String
    let build: Int
    let notes: String
    let ipa: URL
    let sha256: String?
}

enum CarWithinUpdateService {
    static let manifestURL = URL(string: "http://106.13.205.116:8787/version.json")!

    static func latest() async throws -> CarWithinRelease {
        var request = URLRequest(url: manifestURL)
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "CarWithin", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: CWL("更新服务返回异常")])
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["version"] as? String,
              let build = object["build"] as? Int,
              let ipaText = object["ipa"] as? String,
              let ipa = URL(string: ipaText) else {
            throw NSError(domain: "CarWithin", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: CWL("更新信息格式不对")])
        }
        let notes = object["notes"] as? String ?? ""
        let sha256 = object["sha256"] as? String
        return CarWithinRelease(version: version, build: build, notes: notes, ipa: ipa, sha256: sha256)
    }
}

// MARK: - 自有版本记录

struct CarWithinHistoryEntry {
    let version: String
    let date: String
    let notes: String
}
