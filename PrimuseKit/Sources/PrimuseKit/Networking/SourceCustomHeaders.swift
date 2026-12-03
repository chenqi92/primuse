import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 用户给一个音乐源配置的自定义请求头(例如 Cloudflare Access 的
/// `CF-Access-Client-Id` / `CF-Access-Client-Secret`)。
///
/// 它是**凭据**:值只存在钥匙串、加密的凭据包和内存里的注册表,不进 `MusicSource`
/// (`sources.json` 与 CloudKit 载荷都不加密)。名字可以出现在日志里,值永远不行,
/// 所以这个类型自己写了 `description` / `debugDescription`,只带名字,
/// 被插值进日志或错误文字时带不出值。
public struct SourceCustomHeader: Codable, Hashable, Sendable, CustomStringConvertible,
    CustomDebugStringConvertible {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }

    public var description: String { "SourceCustomHeader(name: \(name))" }
    public var debugDescription: String { description }
}

public enum SourceCustomHeaders {
    public static let maximumCount = 16
    public static let maximumNameBytes = 128
    public static let maximumValueBytes = 4_096

    /// 凭据包 `CredentialEntry.extra` 里放这份 JSON 的键。
    public static let credentialExtraKey = "custom_http_headers"

    /// 钥匙串里放这份 JSON 的账号,和 `fnconnect-access.<id>` 同一类附属密钥。
    public static func keychainAccount(sourceID: String) -> String {
        "custom-headers.\(sourceID)"
    }

    /// 这些名字由传输层自己决定,用户填了只会破坏请求(分块、范围读取、主机头……)。
    static let reservedNames: Set<String> = [
        "host", "content-length", "transfer-encoding", "connection", "upgrade", "te",
        "expect", "range", "if-range", "proxy-authorization", "proxy-connection",
    ]

    /// 一行不能保存的原因。`localizationKey` 是 App 里的文案键。
    public enum Violation: Equatable, Sendable {
        case emptyName
        case invalidName
        case nameTooLong
        case reservedName
        case duplicateName
        case invalidValue
        case valueTooLong
        case tooManyHeaders

        public var localizationKey: String {
            switch self {
            case .emptyName: return "custom_header_error_empty_name"
            case .invalidName: return "custom_header_error_invalid_name"
            case .nameTooLong: return "custom_header_error_name_too_long"
            case .reservedName: return "custom_header_error_reserved_name"
            case .duplicateName: return "custom_header_error_duplicate_name"
            case .invalidValue: return "custom_header_error_invalid_value"
            case .valueTooLong: return "custom_header_error_value_too_long"
            case .tooManyHeaders: return "custom_header_error_too_many"
            }
        }
    }

    /// RFC 9110 的 `tchar`。
    private static let tokenCharacters: Set<UInt8> = {
        var set = Set<UInt8>()
        for byte in UInt8(ascii: "a")...UInt8(ascii: "z") { set.insert(byte) }
        for byte in UInt8(ascii: "A")...UInt8(ascii: "Z") { set.insert(byte) }
        for byte in UInt8(ascii: "0")...UInt8(ascii: "9") { set.insert(byte) }
        for byte in "!#$%&'*+-.^_`|~".utf8 { set.insert(byte) }
        return set
    }()

    /// 值两端的空白不算值的一部分;名字不去空白(带空白的名字直接判无效)。
    public static func trimmedValue(_ value: String) -> String {
        value.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
    }

    /// 单行(不含重名检查)的问题。
    public static func violation(name: String, value: String) -> Violation? {
        let nameBytes = Array(name.utf8)
        if nameBytes.isEmpty { return .emptyName }
        if nameBytes.count > maximumNameBytes { return .nameTooLong }
        if name.hasPrefix(":") || nameBytes.contains(where: { !tokenCharacters.contains($0) }) {
            return .invalidName
        }
        if reservedNames.contains(name.lowercased()) { return .reservedName }
        let trimmed = trimmedValue(value)
        if trimmed.utf8.contains(where: { $0 == 0x0D || $0 == 0x0A || $0 == 0x00 }) {
            return .invalidValue
        }
        if trimmed.utf8.count > maximumValueBytes { return .valueTooLong }
        return nil
    }

    /// 每一行的问题,按行号对应。重名只标第二次及以后出现的行;超过上限的行标 `tooManyHeaders`。
    public static func violations(for headers: [SourceCustomHeader]) -> [Int: Violation] {
        var result: [Int: Violation] = [:]
        var seen = Set<String>()
        for (index, header) in headers.enumerated() {
            if index >= maximumCount {
                result[index] = .tooManyHeaders
                continue
            }
            if let problem = violation(name: header.name, value: header.value) {
                result[index] = problem
            } else if !seen.insert(header.name.lowercased()).inserted {
                result[index] = .duplicateName
            }
        }
        return result
    }

    /// 保存前的整理:值两端去空白。调用方应先确认 `violations` 为空。
    public static func normalized(_ headers: [SourceCustomHeader]) -> [SourceCustomHeader] {
        headers.map { SourceCustomHeader(name: $0.name, value: trimmedValue($0.value)) }
    }

    public static func encode(_ headers: [SourceCustomHeader]) -> String? {
        guard !headers.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(headers) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 读回来的 JSON 也要过一遍校验:损坏或被改过的条目(含换行的值之类)直接丢掉,
    /// 不让它们进到请求里。
    public static func decode(_ json: String?) -> [SourceCustomHeader] {
        guard let json, let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([SourceCustomHeader].self, from: data) else {
            return []
        }
        var seen = Set<String>()
        var result: [SourceCustomHeader] = []
        for header in decoded.prefix(maximumCount) {
            guard violation(name: header.name, value: header.value) == nil,
                  seen.insert(header.name.lowercased()).inserted else { continue }
            result.append(SourceCustomHeader(name: header.name, value: trimmedValue(header.value)))
        }
        return result
    }

    /// 哪些源类型有这一节。以后开放别的类型,在这里加一行并在表单加一个条件。
    public static func isSupported(for type: MusicSourceType) -> Bool {
        type.isSubsonicFamily
    }

    /// 自定义头可以带去的源:配置过的全部端点(主地址、局域网、公网、额外线路)。
    /// 方向是单向的:`http://host:80` 配置了,同主机的 `https://host:443` 也算
    /// (`HTTPRedirectSecurityPolicy` 允许的那次升级);反过来、或同主机的别的端口,不算。
    public static func origins(for source: MusicSource) -> Set<NetworkEndpointIdentity> {
        var endpoints: [(String, Int?, Bool)] = []
        if let host = source.host {
            endpoints.append((host, source.port, source.useSsl))
        }
        for candidate in source.diagnosticConnectionCandidates {
            if let endpoint = candidate.endpoint {
                endpoints.append((endpoint.host, endpoint.port, endpoint.useSsl))
            }
        }
        var origins = Set<NetworkEndpointIdentity>()
        for (host, port, useSsl) in endpoints {
            let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let identity = NetworkEndpointIdentity(
                scheme: useSsl ? "https" : "http",
                host: trimmed,
                port: port
            ) else { continue }
            origins.insert(identity)
            if identity.scheme == "http", identity.port == 80,
               let upgraded = NetworkEndpointIdentity(scheme: "https", host: identity.host, port: 443) {
                origins.insert(upgraded)
            }
        }
        return origins
    }

    /// 把一个源当前的凭据同步进进程内注册表。头为空就是注销。
    public static func register(source: MusicSource, headers: [SourceCustomHeader]) {
        guard isSupported(for: source.type), !headers.isEmpty else {
            SourceCustomHeaderStore.shared.unregister(sourceID: source.id)
            return
        }
        SourceCustomHeaderStore.shared.register(
            sourceID: source.id,
            origins: origins(for: source),
            headers: headers
        )
    }
}

/// 进程内、线程安全的注册表:哪个源在哪些源站(协议 + 主机 + 端口)上要带哪些头。
///
/// 头只**按请求**添加,绝不放进 `URLSessionConfiguration.httpAdditionalHeaders`:会话级
/// 的头会在每一次跳转里原样重发,包括跳去别的主机。
///
/// 两个入口,都幂等,可以在每一层重复调用:
/// - `normalizing(_:)` 用在要原样发出去的请求上:只把本源站的头补上
///   (请求里已经有的同名头不覆盖,连接器自己设的说了算)。
/// - `normalizing(_:redirectedFrom:)` 用在跳转的下一跳上:先把从上一跳带过来、
///   而新源站不该收到的头摘掉,再补上新源站的头。
public final class SourceCustomHeaderStore: @unchecked Sendable {
    public static let shared = SourceCustomHeaderStore()

    private struct Entry {
        var origins: Set<NetworkEndpointIdentity>
        var headers: [SourceCustomHeader]
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    public init() {}

    public func register(
        sourceID: String,
        origins: Set<NetworkEndpointIdentity>,
        headers: [SourceCustomHeader]
    ) {
        lock.lock()
        defer { lock.unlock() }
        if origins.isEmpty || headers.isEmpty {
            entries[sourceID] = nil
        } else {
            entries[sourceID] = Entry(origins: origins, headers: headers)
        }
    }

    public func unregister(sourceID: String) {
        lock.lock()
        defer { lock.unlock() }
        entries[sourceID] = nil
    }

    public var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries.isEmpty
    }

    public var registeredSourceIDs: Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(entries.keys)
    }

    /// 注册给这个源的名字(不含值),给诊断用。
    public func registeredHeaderNames(sourceID: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries[sourceID]?.headers.map(\.name) ?? []
    }

    /// 这个 URL 的源站上要带的头。两个源共用一个源站时按源 id 排序,同名头先到先得。
    public func headers(for url: URL?) -> [String: String] {
        guard let url, let origin = NetworkEndpointIdentity(url: url) else { return [:] }
        lock.lock()
        defer { lock.unlock() }
        return Self.headers(for: origin, in: entries)
    }

    /// 要原样发出去的请求(不是跳转出来的下一跳):补上这个请求的源站登记过的头。
    ///
    /// 这里不摘任何头。自定义头只由这两个入口按源站加上,一个新建的请求里不会带着别的源的头;
    /// 而别的连接器自己设的头可能恰好和某个源的自定义头同名同值(反向代理的 Basic 认证和另一台
    /// WebDAV 用同一组账号就是这样),按「同名同值」去摘会把那个源自己的认证摘掉。
    public func normalizing(_ request: URLRequest) -> URLRequest {
        lock.lock()
        let snapshot = entries
        lock.unlock()
        guard !snapshot.isEmpty else { return request }
        return Self.addingHeaders(to: request, from: snapshot)
    }

    /// 跳转的下一跳。URLSession 和各处的跳转规则都会把原请求的头原样带到新地址,
    /// 所以这里先摘:某个源的头(名字和值都相同才算)是从 `previous` 带过来的
    /// (上一跳的源站属于那个源),而新地址的源站不属于那个源,就从请求里拿掉;
    /// 然后补上新源站自己的头。上一跳不明时按最保守的来:凡是新源站不该收到的登记过的头都摘。
    /// 新地址的源站不明(没有主机)时证明不了它属于谁,同样照摘。
    public func normalizing(_ request: URLRequest, redirectedFrom previous: URL?) -> URLRequest {
        lock.lock()
        let snapshot = entries
        lock.unlock()
        guard !snapshot.isEmpty else { return request }

        let origin = request.url.flatMap { NetworkEndpointIdentity(url: $0) }
        let previousOrigin = previous.flatMap { NetworkEndpointIdentity(url: $0) }
        var normalized = request
        let existing = request.allHTTPHeaderFields ?? [:]
        if !existing.isEmpty {
            for entry in snapshot.values {
                if let origin, entry.origins.contains(origin) { continue }
                // 上一跳不属于这个源:请求里即使有同名同值的头,也不是替这个源加上去的。
                if let previousOrigin, !entry.origins.contains(previousOrigin) { continue }
                for header in entry.headers {
                    for (name, value) in existing
                    where name.caseInsensitiveCompare(header.name) == .orderedSame && value == header.value {
                        normalized.setValue(nil, forHTTPHeaderField: name)
                    }
                }
            }
        }
        return Self.addingHeaders(to: normalized, from: snapshot)
    }

    private static func addingHeaders(to request: URLRequest, from entries: [String: Entry]) -> URLRequest {
        guard let origin = request.url.flatMap({ NetworkEndpointIdentity(url: $0) }) else { return request }
        var result = request
        for (name, value) in headers(for: origin, in: entries)
        where result.value(forHTTPHeaderField: name) == nil {
            result.setValue(value, forHTTPHeaderField: name)
        }
        return result
    }

    private static func headers(
        for origin: NetworkEndpointIdentity,
        in entries: [String: Entry]
    ) -> [String: String] {
        var result: [String: String] = [:]
        var taken = Set<String>()
        for sourceID in entries.keys.sorted() {
            guard let entry = entries[sourceID], entry.origins.contains(origin) else { continue }
            for header in entry.headers where taken.insert(header.name.lowercased()).inserted {
                result[header.name] = header.value
            }
        }
        return result
    }
}

/// 没有别的重定向逻辑的会话用它:URLSession 默认会把原请求的头原样带到跳转目标,
/// 这里让每一跳都重新按源站规整一遍,别的主机收不到自定义头。
public final class SourceCustomHeaderRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    public override init() { super.init() }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(SourceCustomHeaderStore.shared.normalizing(
            request, redirectedFrom: response.url ?? task.currentRequest?.url
        ))
    }
}

extension StreamResolverRegistry {
    /// 凭据里带着自定义头(电视端来自 LAN 配对 / iCloud 的凭据包)时,在任何请求之前
    /// 登记到进程内注册表。这里只登记不注销:手机和 Mac 的凭据对象不带这一项,
    /// 注销由各端读取凭据的地方负责(电视端 `TVCredentialStore`,手机端连接器构建)。
    static func registerCustomHeaders(source: MusicSource, credential: SourceCredential?) {
        guard SourceCustomHeaders.isSupported(for: source.type) else { return }
        let headers = SourceCustomHeaders.decode(credential?.extra[SourceCustomHeaders.credentialExtraKey])
        guard !headers.isEmpty else { return }
        SourceCustomHeaders.register(source: source, headers: headers)
    }

    /// `ResolvedStream.headers` 只带给这个源自己的源站:解析出来的 URL 在别处(CDN)就不带。
    static func attachingCustomHeaders(to stream: ResolvedStream) -> ResolvedStream {
        let headers = SourceCustomHeaderStore.shared.headers(for: stream.url)
        guard !headers.isEmpty else { return stream }
        var updated = stream
        for (name, value) in headers
        where !updated.headers.keys.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            updated.headers[name] = value
        }
        return updated
    }
}

/// 播放头里可能带着自定义请求头的值:被插值进日志或错误文字时只给主机和头的名字。
extension ResolvedStream: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "ResolvedStream(host: \(url.host ?? "?"), headerNames: \(headers.keys.sorted()))"
    }

    public var debugDescription: String { description }
}
