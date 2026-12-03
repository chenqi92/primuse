import Foundation

/// 桶放在地址的哪里、签名用哪个地域。列目录、扫描、写回(`S3Source`、电视的列目录)与播放的预签名地址
/// (`S3StreamResolver`)都从这里取,几条路的地址一致。
///
/// - 阿里云 OSS 出于安全只认 virtual-hosted(`bucket.endpoint/key`),path-style 一律回 403
///   `SecondLevelDomainForbidden`。OSS 的 S3 兼容签名用地域 ID(`cn-hangzhou`),由地域域名
///   `oss-cn-hangzhou[-internal].aliyuncs.com`、`s3.oss-cn-hangzhou[-internal].aliyuncs.com`、
///   双栈的 `cn-hangzhou.oss.aliyuncs.com` 定。传输加速域名(`oss-accelerate[-overseas]`)看不出地域,照填的。
/// - 其他 S3 兼容服务(AWS、R2、MinIO、B2……)照旧 path-style(`endpoint/bucket/key`),照旧用填的地域。
public enum S3AddressingPolicy {
    public enum Style: String, Sendable, Equatable {
        case path
        case virtualHosted
    }

    /// 一个桶的请求地址。
    public struct Target: Sendable, Equatable {
        public let style: Style
        /// 规范的 host[:port],即 SigV4 的 host 头。
        public let host: String
        /// 桶这一级在路径里的部分,未编码:path-style 为 `/前缀/桶`,virtual-hosted 为 `/前缀` 或 `/`。
        public let bucketPath: String
        /// 签名用的地域。
        public let region: String

        /// 对象的规范路径(未编码);key 为空时是桶根。
        public func canonicalURI(forKey key: String) -> String {
            let objectKey = S3StreamResolver.normalizedObjectKey(key)
            guard objectKey.isEmpty == false else { return bucketPath }
            return bucketPath.hasSuffix("/") ? bucketPath + objectKey : bucketPath + "/" + objectKey
        }
    }

    public static let defaultRegion = "us-east-1"

    /// `endpoint` 是来源表单里填的主机(可带 scheme、端口、反向代理的路径前缀),`bucket` 是桶(表单的 basePath)。
    public static func target(
        endpoint: String,
        port: Int?,
        scheme: String,
        bucket: String,
        configuredRegion: String?
    ) -> Target {
        let host = S3StreamResolver.host(from: endpoint, port: port, scheme: scheme)
        let endpointPrefix = S3StreamResolver.pathPrefix(from: endpoint, scheme: scheme)
        let trimmedBucket = bucket
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let region = signingRegion(configured: configuredRegion, host: host)
        let segments = trimmedBucket.split(separator: "/").map(String.init)
        guard style(forHost: host) == .virtualHosted, let name = segments.first else {
            return Target(
                style: .path,
                host: host,
                bucketPath: S3StreamResolver.canonicalObjectPath(endpointPrefix: endpointPrefix, bucket: trimmedBucket, key: ""),
                region: region
            )
        }
        return Target(
            style: .virtualHosted,
            host: virtualHostedHost(bucket: name, host: host),
            bucketPath: S3StreamResolver.canonicalObjectPath(
                endpointPrefix: endpointPrefix,
                bucket: segments.dropFirst().joined(separator: "/"),
                key: ""
            ),
            region: region
        )
    }

    /// `host` 为 host[:port]。
    public static func style(forHost host: String) -> Style {
        isAliyunOSS(host: host) ? .virtualHosted : .path
    }

    /// 阿里云 OSS 的域名:`*.aliyuncs.com` 里带 `oss` 或 `oss-…` 这一级。
    public static func isAliyunOSS(host: String) -> Bool {
        let labels = hostLabels(host)
        guard labels.count >= 3, labels.suffix(2) == ["aliyuncs", "com"] else { return false }
        return labels.dropLast(2).contains { $0 == "oss" || $0.hasPrefix("oss-") }
    }

    /// 从 OSS 地域域名读出地域 ID;不是 OSS、加速域名或看不出时为 nil。
    public static func aliyunRegion(fromHost host: String) -> String? {
        guard isAliyunOSS(host: host) else { return nil }
        let labels = Array(hostLabels(host).dropLast(2))
        if let label = labels.last(where: { $0.hasPrefix("oss-") }) {
            return regionID(String(label.dropFirst("oss-".count)))
        }
        // 双栈域名:`cn-hangzhou.oss.aliyuncs.com`。
        if let index = labels.lastIndex(of: "oss"), index > 0 {
            return regionID(labels[index - 1])
        }
        return nil
    }

    /// 签名地域:OSS 以域名里的地域为准(桶只能从它所在地域的域名访问);看不出地域时照填的,
    /// 去掉 `oss-` 前缀与 `-internal` 后缀。其他服务照填的;没填为 `us-east-1`。
    public static func signingRegion(configured: String?, host: String) -> String {
        let configured = (configured ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard isAliyunOSS(host: host) else { return configured.isEmpty ? defaultRegion : configured }
        if let inferred = aliyunRegion(fromHost: host) { return inferred }
        let lowered = configured.lowercased()
        let stripped = lowered.hasPrefix("oss-") ? String(lowered.dropFirst("oss-".count)) : lowered
        return regionID(stripped) ?? (configured.isEmpty ? defaultRegion : configured)
    }

    /// 桶放进域名;用户已经把桶写进 endpoint(`bucket.oss-cn-hangzhou.aliyuncs.com`)时不再加一遍。
    static func virtualHostedHost(bucket: String, host: String) -> String {
        let labels = hostLabels(host)
        if labels.first == bucket.lowercased(), isAliyunOSS(host: labels.dropFirst().joined(separator: ".")) {
            return host
        }
        return "\(bucket).\(host)"
    }

    private static func regionID(_ raw: String) -> String? {
        var region = raw
        if region.hasSuffix("-internal") { region.removeLast("-internal".count) }
        guard region.isEmpty == false, region != "accelerate", region != "accelerate-overseas" else { return nil }
        return region
    }

    /// 小写的域名各级,去掉端口与末尾的点;IP 字面量为空。
    private static func hostLabels(_ host: String) -> [String] {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.hasPrefix("[") == false else { return [] }
        let bare = trimmed.split(separator: ":", maxSplits: 1).first.map(String.init) ?? trimmed
        return bare.split(separator: ".").map(String.init)
    }
}
