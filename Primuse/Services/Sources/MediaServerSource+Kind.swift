import Foundation
import PrimuseKit

extension MediaServerSource.Kind {
    init?(sourceType: MusicSourceType) {
        switch sourceType {
        case .jellyfin:
            self = .jellyfin
        case .emby:
            self = .emby
        case .plex:
            self = .plex
        default:
            return nil
        }
    }
}

extension MediaServerSource {
    /// 限制 GET `Ids=` 批大小，避免长 UUID 列表接近反代默认 8 KB 请求行上限。
    nonisolated static let maximumStragglerIDBatchSize = 80

    nonisolated static func looksLikeUnexpectedHTMLPayload(_ http: HTTPURLResponse, data: Data) -> Bool {
        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if contentType.contains("text/html") { return true }
        let prefix = String(decoding: data.prefix(256), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return prefix.hasPrefix("<!doctype html") || prefix.hasPrefix("<html")
    }
}
