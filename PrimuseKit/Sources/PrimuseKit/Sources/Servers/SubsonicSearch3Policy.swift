import Foundation

/// OpenSubsonic 与 Navidrome 的 `search3` 协议参数、回退条件与异构 JSON 解码辅助。
///
/// 解码策略严格按职责隔离：
/// - 整库同步与专辑分页使用 `SubsonicStrictList`，兼容「单元素写成对象」与「整数 / 字符串 ID」，
///   但绝不吞掉损坏条目，避免缺页被误当作服务端删歌证词；
/// - 实时搜索与元数据刮削使用 `SubsonicLossyList`，单条脏数据只跳过自身，不中断整次检索。
public enum SubsonicSearch3Policy {
    public static let defaultRealtimeAlbumCount = 6
    public static let defaultRealtimeArtistCount = 3
    public static let fallbackAlbumExpansionLimit = 2
    public static let formPostQueryLengthThreshold = 96

    public static func isNavidromeServer(_ serverType: String?) -> Bool {
        serverType?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare("navidrome") == .orderedSame
    }

    /// 用户即使通过通用 `.subsonic`（「Subsonic / OpenSubsonic」）入口添加 Navidrome，
    /// 连接握手识别出 `type == "navidrome"` 后也启用与专用 `.navidrome` 相同的多库范围过滤。
    public static func organizesByServerLibrary(
        sourceType: MusicSourceType,
        serverType: String?
    ) -> Bool {
        sourceType == .navidrome || isNavidromeServer(serverType)
    }

    /// OpenSubsonic 与 Navidrome 均支持 `search3?query=""` 宽页拉取专辑目录；
    /// 若个别服务端省略 `album` 数组，调用方在首页空响应处回退 `getAlbumList2`。
    public static func supportsWideAlbumSearch(
        isOpenSubsonic: Bool,
        serverType: String?
    ) -> Bool {
        SubsonicCatalogPagingPolicy.shouldUseDirectSongSearch(
            isOpenSubsonic: isOpenSubsonic,
            serverType: serverType
        )
    }

    public static func prefersFormPost(
        query: String,
        supportsFormPost: Bool
    ) -> Bool {
        guard supportsFormPost else { return false }
        return query.utf8.count >= formPostQueryLengthThreshold
            || query.contains("&")
            || query.contains("+")
            || query.contains("#")
    }

    public static func realtimeQueryItems(
        query: String,
        songLimit: Int,
        songOffset: Int = 0,
        albumLimit: Int = defaultRealtimeAlbumCount,
        albumOffset: Int = 0,
        artistLimit: Int = defaultRealtimeArtistCount,
        artistOffset: Int = 0,
        musicFolderID: String? = nil
    ) -> [URLQueryItem] {
        var items = [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "artistCount", value: String(max(0, artistLimit))),
            URLQueryItem(name: "artistOffset", value: String(max(0, artistOffset))),
            URLQueryItem(name: "albumCount", value: String(max(0, albumLimit))),
            URLQueryItem(name: "albumOffset", value: String(max(0, albumOffset))),
            URLQueryItem(name: "songCount", value: String(max(0, songLimit))),
            URLQueryItem(name: "songOffset", value: String(max(0, songOffset))),
        ]
        if let musicFolderID, !musicFolderID.isEmpty {
            items.append(URLQueryItem(name: "musicFolderId", value: musicFolderID))
        }
        return items
    }

    /// 仅在服务端确实未实现 `search3` 时回退 `search2`。
    /// 认证失败、权限拒绝、限流、网络超时或已知原生支持 `search3` 的 OpenSubsonic / Navidrome
    /// 服务在遇到传输异常时直接中止，避免用第二次请求把超时等待翻倍。
    public static func shouldFallbackToSearch2(
        isOpenSubsonic: Bool,
        serverType: String?,
        httpStatusCode: Int? = nil,
        subsonicErrorCode: Int? = nil,
        errorMessage: String? = nil
    ) -> Bool {
        if let httpStatusCode {
            if [401, 403, 429, 503].contains(httpStatusCode) {
                return false
            }
            if [404, 405, 410, 501].contains(httpStatusCode) {
                return true
            }
        }
        if let subsonicErrorCode, [40, 41, 50].contains(subsonicErrorCode) {
            return false
        }
        if let errorMessage {
            let normalized = errorMessage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalized == "http 404"
                || normalized == "http 405"
                || normalized == "http 410"
                || normalized == "http 501"
                || normalized.contains("not found")
                || normalized.contains("not implemented")
                || normalized.contains("unknown api")
                || normalized.contains("unknown method")
                || normalized.contains("unsupported method")
                || normalized.contains("unsupported endpoint") {
                return true
            }
        }
        if isOpenSubsonic || isNavidromeServer(serverType) {
            return false
        }
        return subsonicErrorCode == 0
    }
}

/// 兼容字符串与整数形式的 Subsonic / OpenSubsonic 标识符与标量字段。
public enum SubsonicFlexibleValue {
    public static func requiredString<Key: CodingKey>(
        _ container: KeyedDecodingContainer<Key>,
        forKey key: Key
    ) throws -> String {
        if let value = optionalString(container, forKey: key) {
            return value
        }
        throw DecodingError.dataCorruptedError(
            forKey: key,
            in: container,
            debugDescription: "Expected non-empty string or integer identifier for '\(key.stringValue)'"
        )
    }

    public static func optionalString<Key: CodingKey>(
        _ container: KeyedDecodingContainer<Key>,
        forKey key: Key
    ) -> String? {
        guard container.contains(key) else { return nil }
        if let text = try? container.decode(String.self, forKey: key) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let intValue = try? container.decode(Int64.self, forKey: key) {
            return String(intValue)
        }
        if let uintValue = try? container.decode(UInt64.self, forKey: key) {
            return String(uintValue)
        }
        return nil
    }

    public static func optionalInt<Key: CodingKey>(
        _ container: KeyedDecodingContainer<Key>,
        forKey key: Key
    ) -> Int? {
        guard container.contains(key) else { return nil }
        if let value = try? container.decode(Int.self, forKey: key) {
            return value
        }
        if let text = try? container.decode(String.self, forKey: key) {
            return Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    public static func optionalInt64<Key: CodingKey>(
        _ container: KeyedDecodingContainer<Key>,
        forKey key: Key
    ) -> Int64? {
        guard container.contains(key) else { return nil }
        if let value = try? container.decode(Int64.self, forKey: key) {
            return value
        }
        if let text = try? container.decode(String.self, forKey: key) {
            return Int64(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    public static func optionalBool<Key: CodingKey>(
        _ container: KeyedDecodingContainer<Key>,
        forKey key: Key
    ) -> Bool? {
        guard container.contains(key) else { return nil }
        if let flag = try? container.decode(Bool.self, forKey: key) {
            return flag
        }
        if let intFlag = try? container.decode(Int.self, forKey: key) {
            if intFlag == 1 { return true }
            if intFlag == 0 { return false }
        }
        if let text = try? container.decode(String.self, forKey: key) {
            switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        }
        return nil
    }
}

/// 兼容不同 Subsonic / OpenSubsonic 实现的 `getScanStatus.scanStatus` 字段形态：
/// 部分轻量服务或 JS 插件把 `count` / `lastScan` 返回为数字或字符串、省略 `scanning`，或未附带 `scanStatus`。
public struct SubsonicScanStatusPayload: Decodable, Equatable, Sendable {
    public let scanning: Bool
    public let count: Int64?
    public let lastScan: String?
    public let error: String?

    enum CodingKeys: String, CodingKey {
        case scanning, count, lastScan, error
    }

    public init(
        scanning: Bool = false,
        count: Int64? = nil,
        lastScan: String? = nil,
        error: String? = nil
    ) {
        self.scanning = scanning
        self.count = count
        self.lastScan = lastScan
        self.error = error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        scanning = SubsonicFlexibleValue.optionalBool(c, forKey: .scanning) ?? false
        count = SubsonicFlexibleValue.optionalInt64(c, forKey: .count)
        lastScan = SubsonicFlexibleValue.optionalString(c, forKey: .lastScan)
        if let message = try? c.decodeIfPresent(String.self, forKey: .error) {
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            error = trimmed.isEmpty ? nil : trimmed
        } else {
            error = nil
        }
    }
}

public enum SubsonicEnvelopePresence {
    /// 判断 HTTP 200 响应体是否真是 Subsonic JSON 包络（`{"subsonic-response": {...}}`）。
    /// 未实现某接口的插件或反代常以 HTTP 200 返回 HTML / `{}`，借此与「包络有效但单条曲目字段损坏」区分。
    public static func hasSubsonicEnvelope(_ data: Data) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let body = root["subsonic-response"] as? [String: Any] else {
            return false
        }
        return (body["status"] as? String)?.isEmpty == false
            || (body["_attributes"] as? [String: Any])?["status"] is String
    }
}

/// 严格列表解码：兼容 XML→JSON 网关把单元素数组写成单个对象，但任何元素本身损坏仍原样抛错。
/// 用于整库目录走查（`scanSongs` / `songCatalogPage`），防止坏行被静默跳过后触发误删。
public struct SubsonicStrictList<Element: Decodable & Sendable>: Decodable, Sendable {
    public let values: [Element]

    public init(values: [Element]) {
        self.values = values
    }

    public init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        if single.decodeNil() {
            self.values = []
            return
        }
        if var unkeyed = try? decoder.unkeyedContainer() {
            var items: [Element] = []
            if let count = unkeyed.count {
                items.reserveCapacity(count)
            }
            while !unkeyed.isAtEnd {
                items.append(try unkeyed.decode(Element.self))
            }
            self.values = items
            return
        }
        self.values = [try single.decode(Element.self)]
    }
}

/// 宽松列表解码：兼容单元素对象与标准数组，单条元素解码失败仅跳过该条。
/// 仅用于实时搜索与刮削候选，绝不用于整库快照对账。
public struct SubsonicLossyList<Element: Decodable & Sendable>: Decodable, Sendable {
    public let values: [Element]

    private struct LossyElement: Decodable {
        let value: Element?
        init(from decoder: Decoder) throws {
            self.value = try? Element(from: decoder)
        }
    }

    public init(values: [Element]) {
        self.values = values
    }

    public init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        if single.decodeNil() {
            self.values = []
            return
        }
        if let array = try? single.decode([LossyElement].self) {
            self.values = array.compactMap(\.value)
            return
        }
        if let element = try? single.decode(Element.self) {
            self.values = [element]
            return
        }
        self.values = []
    }
}
