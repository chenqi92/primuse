import CryptoKit
import Foundation

/// OpenList(AList v3 的社区分支,接口与 AList v3 相同)的 REST 接口:地址、请求体与应答解析,
/// 全是纯函数,网络在 `OpenListServiceClient`。
///
/// 应答一律是 `{"code": Int, "message": String, "data": T}` 信封,HTTP 状态通常是 200,
/// 成败只看 `code`:200 成功;401 令牌失效或游客被停用;402 要两步验证码;403 文件夹密码
/// 不对或没有权限;429 登录失败太多次;500 服务端或网盘出错。字段形状照 OpenList v4 的 Go 结构
/// (`server/handles/fsread.go`、`auth.go`、`internal/model/user.go`)。
public enum OpenListAPIProtocol {
    /// OpenList 默认监听的端口(没有反代时)。
    public static let defaultPort = 5244
    /// 配置里打开 HTTPS(`scheme.https_port`)时 OpenList 自己监听的端口。
    public static let defaultTLSPort = 5245
    /// `/api/auth/login/hash` 要的密码哈希的盐:sha256("<密码>-<盐>")。写死在服务端
    /// `model.StaticHashSalt`,OpenList 沿用了 AList 的这一串。
    public static let staticHashSalt = "https://github.com/alist-org/alist"
    /// 列目录一页多少项。服务端每次都把整个目录列出来再切页(有缓存),页大一点请求少。
    public static let listPageSize = 1_000
    /// 百度网盘的直链必须带这个 User-Agent,否则拒绝或限速到几十 KB/s(OpenList 的百度驱动
    /// 和 `BaiduPanSource` 用的是同一串)。
    public static let baiduUserAgent = "pan.baidu.com"
    /// 一次应答最多读这么多字节:上万项的目录一页也在几 MB 以内。
    public static let maximumResponseBytes = 24 * 1_024 * 1_024

    // MARK: - 地址

    /// 服务器根地址:`http(s)://主机[:端口][/反代前缀]`。主机里写了协议就以它为准。
    public static func serverBaseURL(host: String, port: Int?, useSSL: Bool, basePath: String?) -> URL? {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return nil }
        let address: String
        if host.contains("://") {
            address = host
        } else {
            let literal = host.filter { $0 == ":" }.count > 1 && !host.contains("/") && !host.contains("[")
                ? "[\(host)]" : host
            address = "\(useSSL ? "https" : "http")://\(literal)"
        }
        guard var parts = URLComponents(string: address),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              parts.host?.isEmpty == false, parts.user == nil, parts.password == nil else { return nil }
        if let port, port > 0, parts.port == nil { parts.port = port }
        if parts.path.isEmpty || parts.path == "/" { parts.path = basePath ?? "" }
        let prefix = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !prefix.split(separator: "/").contains("..") else { return nil }
        parts.path = prefix.isEmpty ? "" : "/\(prefix)"
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    /// 接口地址,`endpoint` 形如 `api/fs/list`,接在反代前缀后面。
    public static func apiURL(baseURL: URL, endpoint: String) -> URL? {
        guard var parts = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        let prefix = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let tail = endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        parts.path = prefix.isEmpty ? "/\(tail)" : "/\(prefix)/\(tail)"
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    // MARK: - 路径

    /// 规整成服务端认的绝对路径:以 `/` 开头、不以 `/` 结尾(根是 `/`)、没有空段。
    /// 带 `.` / `..` 段或控制字符的返回 nil —— 服务端会拒绝相对路径,我们也不该拼出来。
    public static func normalizedPath(_ raw: String) -> String? {
        guard !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        let segments = raw.split(separator: "/", omittingEmptySubsequences: true)
        guard !segments.contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        return "/" + segments.joined(separator: "/")
    }

    public static func join(_ parent: String, _ name: String) -> String {
        let base = normalizedPath(parent) ?? "/"
        return base == "/" ? "/\(name)" : "\(base)/\(name)"
    }

    public static func parentPath(of path: String) -> String {
        guard let normalized = normalizedPath(path), normalized != "/" else { return "/" }
        let parent = (normalized as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    public static func lastComponent(of path: String) -> String {
        guard let normalized = normalizedPath(path), normalized != "/" else { return "" }
        return (normalized as NSString).lastPathComponent
    }

    /// 这条路径和它的各级上级,由近及远,最后是根。找文件夹密码时按这个顺序看:
    /// 服务端的密码设在某一级目录上,对下面所有子目录都生效。
    public static func selfAndAncestors(of path: String) -> [String] {
        guard let normalized = normalizedPath(path) else { return ["/"] }
        var result: [String] = []
        var current = normalized
        while true {
            result.append(current)
            if current == "/" { break }
            current = parentPath(of: current)
        }
        return result
    }

    /// 只留 RFC 3986 的非保留字符,其余一律百分号编码(含 `+`、`#`、`?`、`%`)。服务端
    /// 先 `url.PathUnescape` 再找文件,这样任何文件名都还原得回来。
    private static let pathSegmentAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    public static func encodedPath(_ path: String) -> String {
        guard let normalized = normalizedPath(path), normalized != "/" else { return "/" }
        return normalized.split(separator: "/").map {
            String($0).addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed) ?? String($0)
        }.reduce("") { $0 + "/" + $1 }
    }

    /// 用户的 `base_path` 接上界面里看到的路径。`/api/fs/*` 由服务端自己接,但 `/d` 不登录,
    /// 认的是服务器上的完整路径,签名也是按完整路径算的(OpenList 前端同样先接 `base_path`)。
    public static func serverPath(userBasePath: String?, path: String) -> String? {
        guard let relative = normalizedPath(path) else { return nil }
        guard let base = userBasePath.flatMap(normalizedPath), base != "/" else { return relative }
        return relative == "/" ? base : base + relative
    }

    /// 下载 / 播放地址:`<根地址>/d<编码后的完整路径>[?sign=…]`。服务端按存储的设置要么
    /// 302 到网盘直链,要么自己中转;两种都认 Range。
    public static func downloadURL(baseURL: URL, userBasePath: String?, path: String, sign: String?) -> URL? {
        guard let full = serverPath(userBasePath: userBasePath, path: path), full != "/",
              var parts = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        let prefix = parts.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        parts.percentEncodedPath = (prefix.isEmpty ? "" : "/\(prefix)") + "/d" + encodedPath(full)
        parts.fragment = nil
        if let sign = sign?.trimmingCharacters(in: .whitespacesAndNewlines), !sign.isEmpty {
            parts.percentEncodedQuery = "sign=" + (sign.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed) ?? sign)
        } else {
            parts.percentEncodedQuery = nil
        }
        return parts.url
    }

    // MARK: - 请求体

    /// `/api/auth/login/hash` 的密码字段。
    public static func passwordHash(_ password: String) -> String {
        SHA256.hash(data: Data("\(password)-\(staticHashSalt)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private struct LoginBody: Encodable {
        let username: String
        let password: String
        let otp_code: String
    }

    private struct ListBody: Encodable {
        let path: String
        let password: String
        let page: Int
        let per_page: Int
        let refresh: Bool
    }

    private struct GetBody: Encodable {
        let path: String
        let password: String
    }

    private struct RemoveBody: Encodable {
        let dir: String
        let names: [String]
    }

    /// `hashed` 为 false 时是旧接口 `/api/auth/login` 的明文密码(只给没有 `/login/hash` 的老 AList)。
    public static func loginBody(username: String, password: String, otpCode: String?, hashed: Bool = true) -> Data {
        encode(LoginBody(
            username: username,
            password: hashed ? passwordHash(password) : password,
            otp_code: otpCode?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        ))
    }

    public static func listBody(path: String, password: String?, page: Int, perPage: Int) -> Data {
        encode(ListBody(path: path, password: password ?? "", page: page, per_page: perPage, refresh: false))
    }

    public static func getBody(path: String, password: String?) -> Data {
        encode(GetBody(path: path, password: password ?? ""))
    }

    public static func removeBody(directory: String, names: [String]) -> Data {
        encode(RemoveBody(dir: directory, names: names))
    }

    private static func encode<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)) ?? Data("{}".utf8)
    }

    // MARK: - 应答

    /// 信封里的业务码与说明。HTTP 状态不是 2xx、正文又不是信封时为 nil。
    public struct Envelope: Sendable, Equatable {
        public let code: Int
        public let message: String
    }

    private struct RawEnvelope<T: Decodable>: Decodable {
        let code: Int
        let message: String?
        let data: T?
    }

    private struct Nothing: Decodable {}

    public static func envelope(_ data: Data) -> Envelope? {
        guard let raw = try? JSONDecoder().decode(RawEnvelope<Nothing>.self, from: data) else {
            // `data` 不是对象(比如数组或字符串)时上面会失败,再只读 code / message 一次。
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let code = (object["code"] as? NSNumber)?.intValue else { return nil }
            return Envelope(code: code, message: object["message"] as? String ?? "")
        }
        return Envelope(code: raw.code, message: raw.message ?? "")
    }

    struct RawObject: Decodable {
        let name: String
        let size: LenientInt64?
        let is_dir: Bool?
        let modified: String?
        let sign: String?
        let thumb: String?
        let type: Int?
        let hashinfo: String?
    }

    private struct RawListing: Decodable {
        let content: [RawObject]?
        let total: LenientInt64?
        let write: Bool?
        let provider: String?
    }

    private struct RawFile: Decodable {
        let name: String
        let size: LenientInt64?
        let is_dir: Bool?
        let modified: String?
        let sign: String?
        let thumb: String?
        let type: Int?
        let hashinfo: String?
        let raw_url: String?
        let provider: String?
    }

    private struct RawUser: Decodable {
        let username: String?
        let base_path: String?
        let role: Int?
        let disabled: Bool?
        let permission: LenientInt64?
        let otp: Bool?
    }

    private struct RawToken: Decodable {
        let token: String
    }

    /// Go 的 int64 写成 JSON 数字;个别反代 / 老版本写成字符串。两种都认。
    struct LenientInt64: Decodable {
        let value: Int64
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let number = try? container.decode(Int64.self) {
                value = number
            } else if let double = try? container.decode(Double.self), double.isFinite {
                value = Int64(exactly: double.rounded(.towardZero)) ?? 0
            } else if let text = try? container.decode(String.self), let number = Int64(text) {
                value = number
            } else {
                value = 0
            }
        }
    }

    /// 成功应答里的 `data`。code 不是 200 或 `data` 形状不对时为 nil。
    private static func successData<T: Decodable>(_ type: T.Type, from data: Data) -> T? {
        guard let raw = try? JSONDecoder().decode(RawEnvelope<T>.self, from: data), raw.code == 200 else { return nil }
        return raw.data
    }

    public static func parseToken(_ data: Data) -> String? {
        guard let token = successData(RawToken.self, from: data)?.token
            .trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else { return nil }
        return token
    }

    public static func parseUser(_ data: Data) -> OpenListUser? {
        guard let raw = successData(RawUser.self, from: data) else { return nil }
        return OpenListUser(
            username: raw.username ?? "",
            basePath: raw.base_path.flatMap(normalizedPath) ?? "/",
            isGuest: raw.role == OpenListUser.guestRole,
            isDisabled: raw.disabled ?? false,
            permission: raw.permission?.value ?? 0,
            otpEnabled: raw.otp ?? false
        )
    }

    /// `content` 为 null(空目录)时按空表。名字为空、含 `/` 或是 `.` / `..` 的条目丢掉 ——
    /// 拼进路径会指到别处去。
    public static func parseListing(_ data: Data) -> OpenListListing? {
        guard let raw = successData(RawListing.self, from: data) else { return nil }
        let formatter = makeDateFormatter()
        let objects = (raw.content ?? []).compactMap { object(from: $0, formatter: formatter) }
        let total = raw.total.map { Int(clamping: $0.value) } ?? objects.count
        return OpenListListing(objects: objects, total: max(0, total), provider: providerName(raw.provider), canWrite: raw.write ?? false)
    }

    public static func parseFile(_ data: Data) -> OpenListFileInfo? {
        guard let raw = successData(RawFile.self, from: data) else { return nil }
        let formatter = makeDateFormatter()
        let base = RawObject(
            name: raw.name, size: raw.size, is_dir: raw.is_dir, modified: raw.modified,
            sign: raw.sign, thumb: raw.thumb, type: raw.type, hashinfo: raw.hashinfo
        )
        guard let object = object(from: base, formatter: formatter) else { return nil }
        let rawURL = raw.raw_url.flatMap { text -> URL? in
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: trimmed), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            return url
        }
        return OpenListFileInfo(object: object, rawURL: rawURL, provider: providerName(raw.provider))
    }

    /// `/api/public/settings`:免登录。认得出 OpenList / AList 才算确认(版本号、站点名可能为空)。
    public static func parseServerInfo(_ data: Data) -> OpenListServerInfo? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["code"] as? NSNumber)?.intValue == 200,
              let settings = object["data"] as? [String: Any],
              settings.keys.contains(where: { publicSettingMarkers.contains($0) }) else { return nil }
        func text(_ key: String) -> String? {
            let value = (settings[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }
        return OpenListServerInfo(version: text("version"), siteTitle: text("site_title"))
    }

    /// `/api/public/settings` 里 OpenList 与 AList v3 都有的几个设置名。Go 的 map 按键名排序输出,
    /// 这几个都排得很靠前,只读开头几 KB(地址探测)也看得到。
    public static let publicSettingMarkers: Set<String> = [
        "allow_indexed", "allow_mounted", "announcement", "audio_autoplay", "audio_cover",
        "hide_files", "home_container", "main_color", "site_title", "version",
    ]

    private static func object(from raw: RawObject, formatter: ISO8601DateFormatter) -> OpenListObject? {
        let name = raw.name
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return nil }
        let sign = raw.sign?.trimmingCharacters(in: .whitespacesAndNewlines)
        let thumb = raw.thumb?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hash = raw.hashinfo?.trimmingCharacters(in: .whitespacesAndNewlines)
        return OpenListObject(
            name: name,
            size: max(0, raw.size?.value ?? 0),
            isDirectory: raw.is_dir ?? (raw.type == OpenListObject.folderType),
            modifiedAt: parseDate(raw.modified, formatter: formatter),
            sign: sign?.isEmpty == false ? sign : nil,
            thumbnailURL: thumb.flatMap { $0.isEmpty ? nil : URL(string: $0) },
            hashInfo: hash.flatMap { $0.isEmpty || $0 == "null" || $0 == "{}" ? nil : $0 },
            type: raw.type ?? 0
        )
    }

    private static func providerName(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value.lowercased() != "unknown" else { return nil }
        return value
    }

    // MARK: - 时间

    public static func makeDateFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }

    /// Go 的 RFC 3339 时间,小数秒最多 9 位、时区写 `Z` 或 `+08:00`。小数秒先去掉再解析
    /// (ISO8601DateFormatter 对长小数位不稳);Go 的零值 `0001-01-01T00:00:00Z` 表示不知道。
    public static func parseDate(_ text: String?, formatter: ISO8601DateFormatter) -> Date? {
        guard var value = text?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty,
              !value.hasPrefix("0001-01-01") else { return nil }
        if let dot = value.firstIndex(of: "."),
           let tIndex = value.firstIndex(of: "T"), dot > tIndex {
            var end = value.index(after: dot)
            while end < value.endIndex, value[end].isASCII, value[end].isNumber { end = value.index(after: end) }
            value.removeSubrange(dot..<end)
        }
        guard let date = formatter.date(from: value), date.timeIntervalSince1970 > 0 else { return nil }
        return date
    }

    // MARK: - 播放头

    /// 这个存储驱动出的直链要不要特别的 User-Agent。目前只有百度(`BaiduNetdisk`、
    /// `BaiduPhoto` 等驱动名都以 Baidu 开头)。
    public static func userAgent(forProvider provider: String?) -> String? {
        guard let provider = provider?.lowercased(), provider.hasPrefix("baidu") else { return nil }
        return baiduUserAgent
    }

    /// 按直链的主机判断:302 跳到百度的下载节点时补上那个 User-Agent。
    public static func userAgent(forMediaHost host: String?) -> String? {
        guard let host = host?.lowercased() else { return nil }
        if host == "pcs.baidu.com" || host.hasSuffix(".pcs.baidu.com")
            || host == "baidupcs.com" || host.hasSuffix(".baidupcs.com") {
            return baiduUserAgent
        }
        return nil
    }
}

// MARK: - 值类型

public struct OpenListObject: Sendable, Equatable {
    public static let folderType = 1
    public static let audioType = 3

    public let name: String
    public let size: Int64
    public let isDirectory: Bool
    public let modifiedAt: Date?
    /// `/d` 要带的签名;文件夹没有,服务端没开「全部签名」、目录也没加密码时也是空的。
    public let sign: String?
    public let thumbnailURL: URL?
    /// 服务端的哈希串(`hashinfo`),有就拿来认同尺寸覆盖。
    public let hashInfo: String?
    /// 0 未知、1 文件夹、2 视频、3 音频、4 文本、5 图片。
    public let type: Int

    public init(name: String, size: Int64, isDirectory: Bool, modifiedAt: Date?, sign: String?,
                thumbnailURL: URL?, hashInfo: String?, type: Int) {
        self.name = name
        self.size = size
        self.isDirectory = isDirectory
        self.modifiedAt = modifiedAt
        self.sign = sign
        self.thumbnailURL = thumbnailURL
        self.hashInfo = hashInfo
        self.type = type
    }
}

public struct OpenListListing: Sendable, Equatable {
    public let objects: [OpenListObject]
    /// 整个目录的项数(不是这一页的)。
    public let total: Int
    /// 这个目录挂的存储驱动名(`BaiduNetdisk`、`AliyundriveOpen`、`115 Cloud`、`Local` …)。
    public let provider: String?
    public let canWrite: Bool

    public init(objects: [OpenListObject], total: Int, provider: String?, canWrite: Bool) {
        self.objects = objects
        self.total = total
        self.provider = provider
        self.canWrite = canWrite
    }
}

public struct OpenListFileInfo: Sendable, Equatable {
    public let object: OpenListObject
    /// 服务端为这次请求解析出的直链(可能是网盘的、可能是 `/p` 中转),时效很短。
    public let rawURL: URL?
    public let provider: String?

    public init(object: OpenListObject, rawURL: URL?, provider: String?) {
        self.object = object
        self.rawURL = rawURL
        self.provider = provider
    }
}

public struct OpenListUser: Sendable, Equatable {
    public static let guestRole = 1

    public let username: String
    /// 这个账号能看到的根,`/d` 地址要接在它后面。
    public let basePath: String
    public let isGuest: Bool
    public let isDisabled: Bool
    public let permission: Int64
    public let otpEnabled: Bool

    public init(username: String, basePath: String, isGuest: Bool, isDisabled: Bool, permission: Int64, otpEnabled: Bool) {
        self.username = username
        self.basePath = basePath
        self.isGuest = isGuest
        self.isDisabled = isDisabled
        self.permission = permission
        self.otpEnabled = otpEnabled
    }
}

public struct OpenListServerInfo: Sendable, Equatable {
    public let version: String?
    public let siteTitle: String?

    public init(version: String?, siteTitle: String?) {
        self.version = version
        self.siteTitle = siteTitle
    }
}
