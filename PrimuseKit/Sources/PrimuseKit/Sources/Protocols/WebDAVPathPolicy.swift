import Foundation

/// Keeps WebDAV response paths in the source-relative namespace even when a
/// reverse proxy exposes the upstream `/dav` root under a longer public path.
/// Some servers return upstream hrefs in PROPFIND responses, while clients
/// resolve operations against the configured public base URL.
public struct WebDAVPathPolicy: Equatable, Sendable {
    public let basePath: String

    public init(basePath: String?) {
        self.basePath = Self.normalizeAbsolutePath(basePath ?? "/")
    }

    /// 只改本次验证的直连线路。保留反代前缀、手选线路和其他地址各自的目录。
    public static func appendingDAV(to source: MusicSource, route: SourceConnectionCandidateKind) -> MusicSource? {
        guard source.type == .webdav, var configuration = source.effectiveConnectionConfiguration,
              var endpoint = source.connectionCandidates.first(where: { $0.kind == route })?.endpoint else { return nil }
        let prefix = endpoint.pathPrefix ?? ""
        let components = prefix.split(separator: "/").map { ($0.removingPercentEncoding ?? String($0)).lowercased() }
        guard !components.contains(where: { ["dav", "webdav", ".", ".."].contains($0) }) else { return nil }
        endpoint.pathPrefix = (prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix) + "/dav"
        switch route {
        case .localAddress: configuration.localEndpoint = endpoint
        case .publicAddress: configuration.publicEndpoint = endpoint
        case .alternative(let id):
            guard let index = configuration.additionalEndpoints.firstIndex(where: { $0.id == id }) else { return nil }
            configuration.additionalEndpoints[index].endpoint = endpoint
        case .vendorRemote, .palveniConnect: return nil
        }
        var updated = source
        updated.connectionConfiguration = configuration
        return updated.projectingPreferredConnectionForLegacy()
    }

    /// Converts a PROPFIND `<D:href>` to a source-relative path, resolving a
    /// relative reference against the configured base URL.
    ///
    /// Only the path is read. RFC 4918 lets a server answer with an absolute
    /// path or a full URI, and a server behind a reverse proxy, a tunnel or a
    /// CDN routinely builds that URI from its own upstream address — an href of
    /// `http://192.168.1.10:5005/dav/Music/` while the client is connected to
    /// `https://dav.example.com`. The href's scheme, host and port never
    /// address a request, because every follow-up call is built from the
    /// configured base URL plus the source path returned here, so a mismatch
    /// says nothing about whether the entry belongs to this source. Scope is
    /// enforced by `sourcePath(forServerPath:)`, which keeps the result inside
    /// the configured root and rejects parent references.
    public func sourcePath(
        forHref href: String,
        baseURL: URL,
        requestURL: URL? = nil
    ) -> String? {
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let rawServerPath = Self.resolveRawServerPath(
                  href: trimmed,
                  against: requestURL ?? baseURL
              ) else {
            return nil
        }
        return sourcePath(forServerPath: rawServerPath)
    }

    /// Converts an absolute server href/path to a source-relative path. The
    /// full configured root is preferred; its final component is also accepted
    /// for reverse proxies that expose an upstream WebDAV root such as `/dav`
    /// without rewriting XML response bodies.
    public func sourcePath(forServerPath serverPath: String) -> String? {
        let decodedPath = Self.decodePercentEncodedOnce(serverPath)
        guard decodedPath.hasPrefix("/"),
              !decodedPath.utf8.contains(0),
              !Self.containsParentReference(decodedPath) else {
            return nil
        }

        let targetPath = Self.normalizeAbsolutePath(decodedPath)
        guard basePath != "/" else { return targetPath }

        var candidateRoots = [basePath]
        if let leaf = basePath.split(separator: "/").last {
            let upstreamRoot = "/\(leaf)"
            if upstreamRoot != basePath {
                candidateRoots.append(upstreamRoot)
            }
        }
        for candidateRoot in candidateRoots {
            if targetPath == candidateRoot {
                return "/"
            }
            if targetPath.hasPrefix(candidateRoot + "/") {
                return String(targetPath.dropFirst(candidateRoot.count))
            }
        }
        return nil
    }

    private static func resolveRawServerPath(href: String, against resolutionURL: URL) -> String? {
        if let schemeSeparator = href.range(of: "://"),
           isSchemeToken(href[..<schemeSeparator.lowerBound]) {
            let afterScheme = href[schemeSeparator.upperBound...]
            guard let slash = afterScheme.firstIndex(of: "/") else {
                return afterScheme.isEmpty ? nil : "/"
            }
            return String(afterScheme[slash...])
        }

        if href.hasPrefix("//") {
            let afterSlashes = href.dropFirst(2)
            guard let slash = afterSlashes.firstIndex(of: "/") else {
                return afterSlashes.isEmpty ? nil : "/"
            }
            return String(afterSlashes[slash...])
        }

        if let colon = href.firstIndex(of: ":"),
           isSchemeToken(href[..<colon]),
           (href.firstIndex(of: "/").map { colon < $0 } ?? true) {
            return nil
        }

        if href.hasPrefix("/") {
            return href
        }

        let baseEncodedPath = rawEncodedPath(of: resolutionURL)
        if baseEncodedPath.hasSuffix("/") {
            return baseEncodedPath + href
        }
        if let lastSlash = baseEncodedPath.lastIndex(of: "/") {
            return String(baseEncodedPath[...lastSlash]) + href
        }
        return "/" + href
    }

    private static func rawEncodedPath(of url: URL) -> String {
        if let encoded = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath,
           !encoded.isEmpty {
            return encoded
        }
        let path = url.path
        return path.isEmpty ? "/" : path
    }

    private static func isSchemeToken(_ value: Substring) -> Bool {
        guard let first = value.first, first.isASCII && first.isLetter else { return false }
        return value.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == ".")
        }
    }

    private static func decodePercentEncodedOnce(_ raw: String) -> String {
        let utf8 = Array(raw.utf8)
        guard utf8.contains(0x25) else { return raw }
        var decoded: [UInt8] = []
        decoded.reserveCapacity(utf8.count)
        var index = 0
        while index < utf8.count {
            if utf8[index] == 0x25,
               index + 2 < utf8.count,
               let hi = hexNibble(utf8[index + 1]),
               let lo = hexNibble(utf8[index + 2]) {
                decoded.append((hi << 4) | lo)
                index += 3
            } else {
                decoded.append(utf8[index])
                index += 1
            }
        }
        return String(decoding: decoded, as: UTF8.self)
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        case 0x61...0x66: byte - 0x61 + 10
        default: nil
        }
    }

    private static func containsParentReference(_ path: String) -> Bool {
        path.split(separator: "/", omittingEmptySubsequences: false)
            .contains { $0 == ".." }
    }

    private static func normalizeAbsolutePath(_ path: String) -> String {
        var segments: [Substring] = []
        for segment in path.split(separator: "/", omittingEmptySubsequences: true) {
            if segment == "." { continue }
            if segment == ".." {
                if !segments.isEmpty { segments.removeLast() }
                continue
            }
            segments.append(segment)
        }
        guard !segments.isEmpty else { return "/" }
        return "/" + segments.joined(separator: "/")
    }
}
