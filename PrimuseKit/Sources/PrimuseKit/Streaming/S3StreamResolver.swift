import CryptoKit
import Foundation

/// Persists the last trusted S3 server clock adjustment per source. The normal
/// signed connector learns this from a failed response's RFC 7231 `Date` header;
/// the presigned playback resolver then uses the same correction after relaunch.
public enum S3ClockSkewPolicy {
    private static let keyPrefix = "primuse.s3.clockOffset."
    private static let maximumAdjustment: TimeInterval = 24 * 60 * 60

    public static func correctedDate(for sourceID: String, now: Date = Date()) -> Date {
        now.addingTimeInterval(storedOffset(for: sourceID))
    }

    public static func storedOffset(for sourceID: String) -> TimeInterval {
        UserDefaults.standard.double(forKey: keyPrefix + sourceID)
    }

    public static func store(offset: TimeInterval, for sourceID: String) {
        guard offset.isFinite, abs(offset) <= maximumAdjustment else { return }
        UserDefaults.standard.set(offset, forKey: keyPrefix + sourceID)
    }

    public static func adjustment(
        serverDateHeader: String,
        localDate: Date = Date()
    ) -> TimeInterval? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss zzz"
        guard let serverDate = formatter.date(from: serverDateHeader) else { return nil }
        let offset = serverDate.timeIntervalSince(localDate)
        guard offset.isFinite,
              abs(offset) <= maximumAdjustment else { return nil }
        return offset
    }

    public static func learnedOffset(
        statusCode: Int,
        serverDateHeader: String?,
        responseBody: Data?,
        for sourceID: String,
        localDate: Date = Date()
    ) -> TimeInterval? {
        guard statusCode == 400 || statusCode == 403,
              let serverDateHeader else { return nil }
        if let responseBody, !responseBody.isEmpty {
            let text = String(decoding: responseBody, as: UTF8.self).lowercased()
            let isClockRelated = text.contains("requesttimetoo")
                || text.contains("requestexpired")
                || text.contains("signaturedoesnotmatch")
            guard isClockRelated else { return nil }
        }
        guard let offset = adjustment(serverDateHeader: serverDateHeader, localDate: localDate) else {
            return nil
        }
        store(offset: offset, for: sourceID)
        return offset
    }

    @discardableResult
    public static func synchronizeIfNeeded(
        statusCode: Int,
        serverDateHeader: String?,
        currentOffset: TimeInterval,
        for sourceID: String,
        localDate: Date = Date()
    ) -> TimeInterval? {
        guard (200...299).contains(statusCode),
              let serverDateHeader,
              let offset = adjustment(serverDateHeader: serverDateHeader, localDate: localDate),
              abs(offset - currentOffset) >= 1 else { return nil }
        store(offset: offset, for: sourceID)
        return offset
    }
}

/// S3 / S3 兼容(MinIO 等)的流式解析 —— 生成 SigV4 **预签名 GET URL**(鉴权放 query,
/// AVPlayer 可直接播;iOS 端用的是 Authorization 头签名,不适合直接喂给 AVPlayer)。
///
/// 字段映射(同 iOS S3Source):host=endpoint、basePath=bucket、extraConfig JSON 的
/// `region`、username=accessKey、password(凭据)=secretKey。采用 path-style:
/// `scheme://endpoint/bucket/key`。
public struct S3StreamResolver: StreamResolver {
    static let service = "s3"
    static let presignExpires = 3600   // 预签名有效期(秒)

    public init() {}

    public func streamURL(for song: Song,
                          source: MusicSource,
                          credential: SourceCredential?) async throws -> URL {
        let accessKey = credential?.username ?? source.username ?? ""
        guard let secretKey = credential?.password, !secretKey.isEmpty, !accessKey.isEmpty else {
            throw StreamResolveError.missingCredential
        }
        let endpoint = (source.host ?? "s3.amazonaws.com").trimmingCharacters(in: .whitespaces)
        let bucket = (source.basePath ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let region = Self.region(from: source.extraConfig)
        let key = Self.normalizedObjectKey(song.filePath)
        guard !bucket.isEmpty, !key.isEmpty else { throw StreamResolveError.cannotBuildURL }

        let scheme = source.useSsl ? "https" : "http"
        let host = Self.host(from: endpoint, port: source.port, scheme: scheme)
        let endpointPrefix = Self.pathPrefix(from: endpoint, scheme: scheme)
        let canonicalURI = Self.canonicalObjectPath(
            endpointPrefix: endpointPrefix,
            bucket: bucket,
            key: key
        )
        let correctedDate = S3ClockSkewPolicy.correctedDate(for: source.id)
        let (amzDate, dateStamp) = Self.timestamps(correctedDate)

        guard let url = Self.presignedURL(method: "GET", scheme: scheme, host: host,
                                          canonicalURI: canonicalURI, accessKey: accessKey,
                                          secretKey: secretKey, region: region, service: Self.service,
                                          amzDate: amzDate, dateStamp: dateStamp, expires: Self.presignExpires) else {
            throw StreamResolveError.cannotBuildURL
        }
        return url
    }

    // MARK: - SigV4 预签名(纯函数,可单测)

    /// 生成 SigV4 预签名 URL。amzDate/dateStamp 注入以便测试对齐 AWS 官方向量。
    /// `additionalQuery` 供列举对象这类带查询参数的请求使用(如 list-type / prefix /
    /// delimiter)。SigV4 要求所有 query 都参与规范化,不能签完再拼。
    public static func presignedURL(method: String, scheme: String, host: String, canonicalURI: String,
                             accessKey: String, secretKey: String, region: String, service: String,
                             amzDate: String, dateStamp: String, expires: Int,
                             additionalQuery: [(String, String)] = []) -> URL? {
        let scope = "\(dateStamp)/\(region)/\(service)/aws4_request"
        // 待签名 query(不含 X-Amz-Signature),按名字典序。
        let params: [(String, String)] = additionalQuery + [
            ("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
            ("X-Amz-Credential", "\(accessKey)/\(scope)"),
            ("X-Amz-Date", amzDate),
            ("X-Amz-Expires", String(expires)),
            ("X-Amz-SignedHeaders", "host"),
        ]
        let canonicalQuery = params
            .map { (uriEncode($0.0, encodeSlash: true), uriEncode($0.1, encodeSlash: true)) }
            .sorted { $0.0 < $1.0 }
            .map { "\($0.0)=\($0.1)" }
            .joined(separator: "&")

        let canonicalHeaders = "host:\(host)\n"
        let signedHeaders = "host"
        let canonicalRequest = [
            method,
            uriEncode(canonicalURI, encodeSlash: false),
            canonicalQuery,
            canonicalHeaders,
            signedHeaders,
            "UNSIGNED-PAYLOAD",
        ].joined(separator: "\n")

        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            scope,
            sha256Hex(canonicalRequest),
        ].joined(separator: "\n")

        let kDate = hmac(key: Data("AWS4\(secretKey)".utf8), data: Data(dateStamp.utf8))
        let kRegion = hmac(key: kDate, data: Data(region.utf8))
        let kService = hmac(key: kRegion, data: Data(service.utf8))
        let kSigning = hmac(key: kService, data: Data("aws4_request".utf8))
        let signature = hmac(key: kSigning, data: Data(stringToSign.utf8))
            .map { String(format: "%02x", $0) }.joined()

        return URL(string: "\(scheme)://\(host)\(uriEncode(canonicalURI, encodeSlash: false))?\(canonicalQuery)&X-Amz-Signature=\(signature)")
    }

    public static func region(from extraConfig: String?) -> String {
        guard let data = extraConfig?.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let region = json["region"] as? String, !region.isEmpty else {
            return "us-east-1"
        }
        return region
    }

    /// 取 canonical host[:port]，去掉可能带的 scheme 与路径；若 endpoint
    /// 本身没有端口，则采用来源表单单独保存的端口。
    public static func host(from endpoint: String, port: Int? = nil, scheme: String = "https") -> String {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasScheme = trimmed.contains("://")
        let candidateHost: String
        if !hasScheme,
           trimmed.filter({ $0 == ":" }).count > 1,
           !trimmed.hasPrefix("[") {
            candidateHost = "[\(trimmed)]"
        } else {
            candidateHost = trimmed
        }
        let candidate = hasScheme ? trimmed : "\(scheme)://\(candidateHost)"

        if let components = URLComponents(string: candidate),
           let parsedHost = components.host,
           !parsedHost.isEmpty {
            let hostPart = parsedHost.contains(":") && !parsedHost.hasPrefix("[")
                ? "[\(parsedHost)]"
                : parsedHost
            if let effectivePort = components.port ?? port {
                let defaultPort = scheme.lowercased() == "https" ? 443 : 80
                if effectivePort != defaultPort {
                    return "\(hostPart):\(effectivePort)"
                }
            }
            return hostPart
        }

        var fallback = trimmed
        if let range = fallback.range(of: "://") { fallback = String(fallback[range.upperBound...]) }
        if let slash = fallback.firstIndex(of: "/") { fallback = String(fallback[..<slash]) }
        return fallback
    }

    /// A reverse proxy may expose an S3-compatible service below a path while
    /// the source-wide `basePath` remains the bucket. The prefix participates
    /// in SigV4's canonical URI and therefore must not be discarded.
    public static func pathPrefix(from endpoint: String, scheme: String = "https") -> String? {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "\(scheme)://\(trimmed)"
        guard let components = URLComponents(string: candidate) else { return nil }
        let decoded = components.percentEncodedPath.removingPercentEncoding
            ?? components.path
        let normalized = decoded.trimmingCharacters(in: CharacterSet(charactersIn: " /"))
        return normalized.isEmpty ? nil : normalized
    }

    public static func normalizedObjectKey(_ rawPath: String) -> String {
        var key = rawPath
        while key.hasPrefix("/") { key.removeFirst() }
        return key
    }

    public static func canonicalObjectPath(
        endpointPrefix: String?,
        bucket: String,
        key: String
    ) -> String {
        var segments = [endpointPrefix, bucket]
            .compactMap { $0 }
            .map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            }
            .filter { $0.isEmpty == false }
        let objectKey = normalizedObjectKey(key)
        if objectKey.isEmpty == false {
            segments.append(objectKey)
        }
        return "/" + segments.joined(separator: "/")
    }

    public static func timestamps(_ date: Date) -> (amzDate: String, dateStamp: String) {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = f.string(from: date)
        f.dateFormat = "yyyyMMdd"
        let dateStamp = f.string(from: date)
        return (amzDate, dateStamp)
    }

    /// AWS 风格 URI 编码:只保留 unreserved 字符,其余 %XX;encodeSlash 决定 `/` 是否编码。
    static func uriEncode(_ string: String, encodeSlash: Bool) -> String {
        var result = ""
        for byte in Array(string.utf8) {
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39,  // A-Z a-z 0-9
                 0x2D, 0x2E, 0x5F, 0x7E:                 // - . _ ~
                result.unicodeScalars.append(UnicodeScalar(byte))
            case 0x2F where !encodeSlash:                // /
                result.append("/")
            default:
                result.append(String(format: "%%%02X", byte))
            }
        }
        return result
    }

    private static func sha256Hex(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func hmac(key: Data, data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }
}
