import Foundation

/// Decides whether an SMB transport failure should discard the current
/// session and repeat the operation on a fresh connection.
public enum SMBConnectionRecoveryPolicy {
    public static let maximumReconnectAttempts = 1

    public static func shouldReconnect(
        errorDomain: String,
        errorCode: Int,
        completedReconnectAttempts: Int
    ) -> Bool {
        guard completedReconnectAttempts < maximumReconnectAttempts,
              errorDomain == NSPOSIXErrorDomain else {
            return false
        }

        return [
            POSIXErrorCode.ECONNRESET,
            .EPIPE,
            .EBADF,
            .ENOTCONN,
            .ETIMEDOUT,
            .ENETRESET,
            // AMSMB2 reports a successful SMB callback without its required
            // payload as ENODATA. This is a broken session/response, not an
            // empty directory; reconnecting is safe and avoids a false scan
            // failure for otherwise accessible shares.
            .ENODATA,
        ].contains { Int($0.rawValue) == errorCode }
    }
}

/// Pure SMB URL, share visibility, remote path, and error-summary rules shared
/// across platforms so AMSMB2 sessions never embed `:445` into SMB2 `TREE_CONNECT`
/// UNC paths (`\\host:445\IPC$`) and reject macOS `smbd` user shares.
public enum SMBURLPolicy {
    public static let defaultPort = 445

    public enum ResolvedPath: Equatable, Sendable {
        case serverRoot
        case share(name: String, relativePath: String)
    }

    public static func isIPv4Literal(_ host: String) -> Bool {
        host.range(of: #"^\d{1,3}(\.\d{1,3}){3}$"#, options: .regularExpression) != nil
    }

    public static func isIPv6Literal(_ host: String) -> Bool {
        let stripped = unbracketedHost(host)
        return stripped.contains(":") && !isIPv4Literal(stripped)
    }

    /// Builds the `smb://` server URL passed to `AMSMB2`'s `SMB2Manager`.
    /// Omits `:445` when `port == defaultPort` so `libsmb2` connects on standard
    /// TCP 445 without leaking `:445` into the `TREE_CONNECT` UNC host field.
    public static func serverURL(connectHost: String, port: Int = defaultPort) -> URL? {
        let cleanHost = unbracketedHost(connectHost)
        guard !cleanHost.isEmpty, (1...65_535).contains(port) else { return nil }
        let hostPart = cleanHost.contains(":") ? "[\(cleanHost)]" : cleanHost
        let urlString = port == defaultPort
            ? "smb://\(hostPart)"
            : "smb://\(hostPart):\(port)"
        return URL(string: urlString)
    }

    /// Formats `scheme:port` for address-probe logs using the source's actual
    /// transport protocol rather than unconditionally printing `http:445`.
    public static func probeSelectionLabel(
        sourceType: MusicSourceType,
        candidate: SourceConnectionCandidatePlanner.Candidate
    ) -> String {
        let scheme: String
        if sourceType.usesHTTPTransport {
            scheme = candidate.httpScheme
        } else if sourceType == .ftp {
            scheme = candidate.useSsl ? "ftps" : "ftp"
        } else {
            scheme = SourceAddressInputPolicy.acceptedSchemes(for: sourceType).first
                ?? candidate.httpScheme
        }
        return "\(scheme):\(candidate.port)"
    }

    /// Hides `$`-suffixed administrative shares (`IPC$`, `ADMIN$`, `C$`, `print$`)
    /// while keeping macOS home shares that `listShares(enumerateHidden: true)`
    /// surfaces because `smbd` marks user directories with `STYPE_SPECIAL`.
    public static func isUserVisibleShare(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !trimmed.hasSuffix("$")
    }

    public static func isUserVisibleEntry(_ name: String) -> Bool {
        guard !name.isEmpty, !name.hasPrefix(".") else { return false }
        let lower = name.lowercased()
        return lower != "thumbs.db" && lower != "desktop.ini"
    }

    public static func normalizeShareName(_ shareName: String) -> String {
        shareName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    public static func normalizeRemotePath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "/" }
        let components = trimmed
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        return components.isEmpty ? "/" : "/" + components.joined(separator: "/")
    }

    public static func appendPathComponent(_ component: String, to path: String) -> String {
        let normalizedBase = normalizeRemotePath(path)
        let sanitized = component.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !sanitized.isEmpty else { return normalizedBase }
        return normalizedBase == "/" ? "/" + sanitized : normalizedBase + "/" + sanitized
    }

    public static func resolvePath(_ path: String, configuredShare: String) -> ResolvedPath {
        let normalizedPath = normalizeRemotePath(path)
        let normalizedShare = normalizeShareName(configuredShare)
        if !normalizedShare.isEmpty {
            let prefixedShareRoot = "/\(normalizedShare)"
            if normalizedPath == prefixedShareRoot {
                return .share(name: normalizedShare, relativePath: "/")
            }
            if normalizedPath.hasPrefix(prefixedShareRoot + "/") {
                let relative = String(normalizedPath.dropFirst(prefixedShareRoot.count))
                return .share(name: normalizedShare, relativePath: relative.isEmpty ? "/" : relative)
            }
            return .share(name: normalizedShare, relativePath: normalizedPath)
        }
        guard normalizedPath != "/" else { return .serverRoot }
        let components = normalizedPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        guard let shareName = components.first else { return .serverRoot }
        let rest = components.dropFirst()
        let relativePath = rest.isEmpty ? "/" : "/" + rest.joined(separator: "/")
        return .share(name: shareName, relativePath: relativePath)
    }

    /// Compact, credential- and path-redacted `NSError` domain+code chain for
    /// SMB and directory-browser failure diagnostics.
    public static func errorSummary(_ error: Error) -> String {
        var parts: [String] = []
        var current: NSError? = error as NSError
        var depth = 0
        while let nsError = current, depth < 4 {
            parts.append("\(nsError.domain)(\(nsError.code))")
            if let next = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
                current = next
            } else if let multiple = nsError.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError],
                      let first = multiple.first {
                current = first
            } else {
                current = nil
            }
            depth += 1
        }
        return parts.joined(separator: "->")
    }

    private static func unbracketedHost(_ host: String) -> String {
        var trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]"), trimmed.count >= 2 {
            trimmed.removeFirst()
            trimmed.removeLast()
        }
        return trimmed
    }
}
