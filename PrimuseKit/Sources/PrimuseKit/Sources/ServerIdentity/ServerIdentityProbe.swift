import Foundation

/// 哪些协议有免登录、稳定的服务器身份，去哪里读，怎么从响应里取出来。纯判定，不发请求。
///
/// 只收真正的「这一台」标识，不拿横幅、版本号、主机名凑数：
/// - Jellyfin / Emby：`GET /System/Info/Public` 的 `Id`，安装时生成、存在服务器配置里。
/// - Plex：`GET /identity` 的 `machineIdentifier`，Plex Media Server 安装时生成。
///
/// 其余协议没有这样的标识，保持原来的行为。
public enum ServerIdentityProbe {
    /// 正文读到这里就够了；一个搞错了的地址可能回一个很大的页面。
    public static let maximumBodyBytes = 64 * 1_024
    /// 私网上的一次往返；比登录的预算短得多，卡住时不拖慢换线路。
    public static let requestTimeout: TimeInterval = 6

    public enum Reading: Sendable, Equatable {
        case observation(ServerIdentityPinPolicy.Observation)
        /// 服务端暂时答不了（启动中、网关出错、限流）：不下结论，按传输失败处理。
        case unavailable
    }

    /// 身份所在的协议家族。Jellyfin 由 Emby 分出，`/System/Info/Public` 的 `Id` 是同一种东西。
    public static func family(for sourceType: MusicSourceType) -> String? {
        switch sourceType {
        case .jellyfin, .emby: return "mediabrowser"
        case .plex: return "plex"
        default: return nil
        }
    }

    public static func isCovered(_ sourceType: MusicSourceType) -> Bool {
        family(for: sourceType) != nil
    }

    /// 相对服务根的免登录路径（反代前缀由调用方接上）。
    public static func path(for sourceType: MusicSourceType) -> String? {
        switch sourceType {
        case .jellyfin, .emby: return "/System/Info/Public"
        case .plex: return "/identity"
        default: return nil
        }
    }

    /// 免登录读取的完整地址：服务根（含反代前缀）后面接上路径。
    public static func requestURL(baseURL: URL, sourceType: MusicSourceType) -> URL? {
        guard let path = path(for: sourceType) else { return nil }
        let base = baseURL.absoluteString.hasSuffix("/")
            ? String(baseURL.absoluteString.dropLast())
            : baseURL.absoluteString
        return URL(string: base + path)
    }

    public static func read(statusCode: Int, body: Data, sourceType: MusicSourceType) -> Reading {
        if (500...599).contains(statusCode) || statusCode == 408 || statusCode == 429 {
            return .unavailable
        }
        guard (200...299).contains(statusCode), let family = family(for: sourceType) else {
            return .observation(.absent)
        }
        let value: String?
        switch family {
        case "mediabrowser": value = mediaBrowserIdentity(in: body)
        case "plex": value = plexIdentity(in: body)
        default: value = nil
        }
        guard let value, let identity = normalized(value) else { return .observation(.absent) }
        return .observation(.identity(identity))
    }

    /// 比较用的写法：去空白、小写、去掉 GUID 里的连字符。不像一个标识的值（太短、太长、
    /// 夹着别的字符）不算身份。
    public static func normalized(_ rawValue: String) -> String? {
        let value = rawValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "")
        guard (8...128).contains(value.count),
              value.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_") }) else {
            return nil
        }
        return value
    }

    private static func mediaBrowserIdentity(in body: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        return object["Id"] as? String
    }

    /// `/identity` 默认回 XML（`<MediaContainer … machineIdentifier="…">`），带
    /// `Accept: application/json` 时回 JSON；两种都认。
    private static func plexIdentity(in body: Data) -> String? {
        if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            let container = object["MediaContainer"] as? [String: Any] ?? object
            return container["machineIdentifier"] as? String
        }
        guard let text = String(data: body, encoding: .utf8),
              let range = text.range(of: #"machineIdentifier\s*=\s*"([^"]*)""#, options: .regularExpression) else {
            return nil
        }
        let match = String(text[range])
        guard let open = match.firstIndex(of: "\""), let close = match.lastIndex(of: "\""), open < close else {
            return nil
        }
        return String(match[match.index(after: open)..<close])
    }
}
