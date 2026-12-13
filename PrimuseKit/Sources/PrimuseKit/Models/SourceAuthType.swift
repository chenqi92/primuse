import Foundation

// MARK: - Auth Types

public enum SourceAuthType: String, Codable, Sendable {
    case password
    case sshKey
    case apiKey
    case cookie
    case oauth
    case none
}

public enum FTPEncryption: String, Codable, Sendable, CaseIterable {
    case none
    case implicitTLS
    case explicitTLS

    public var displayName: String {
        switch self {
        case .none: return PMString("ftp.encryption.none")
        case .implicitTLS: return PMString("ftp.encryption.implicitTLS")
        case .explicitTLS: return PMString("ftp.encryption.explicitTLS")
        }
    }
}

/// FTP 的数据连接怎么建立。
public enum FTPDataConnectionMode: String, Codable, Sendable, CaseIterable {
    /// 先试 EPSV,服务器不支持再用 PASV;PASV 报出的是内网地址时改连用户填的服务器地址。
    case automatic
    /// PASV:连服务器在回复里报出的地址(报的是内网地址而用户填的不是时,改连用户填的地址)。
    case passive
    /// EPSV:回复里只有端口,连的是用户填的服务器地址。
    case extendedPassive
    /// PORT / EPRT:本机开端口,服务器连进来。只在与服务器同一网络时连得上,蜂窝网络和
    /// 大多数路由器后面收不到服务器发起的连接。
    case active

    public var displayName: String {
        switch self {
        case .automatic: return PMString("ftp.data_connection.automatic")
        case .passive: return PMString("ftp.data_connection.passive")
        case .extendedPassive: return PMString("ftp.data_connection.extendedPassive")
        case .active: return PMString("ftp.data_connection.active")
        }
    }
}

public enum NFSVersion: String, Codable, Sendable, CaseIterable {
    case auto
    case v3
    case v4

    public var displayName: String {
        switch self {
        case .auto: return PMString("nfs.version.auto")
        case .v3: return "NFSv3"
        case .v4: return "NFSv4"
        }
    }

    /// Ordered protocol attempts used by the connector. Auto deliberately
    /// prefers v3 for broad NAS compatibility, then falls back to v4.
    public var connectionAttemptOrder: [NFSVersion] {
        switch self {
        case .auto: return [.v3, .v4]
        case .v3: return [.v3]
        case .v4: return [.v4]
        }
    }

    /// Whether a v3-only client can make this mode's first connection attempt.
    /// Auto qualifies because it deliberately starts with v3, but the caller
    /// must not claim that it can perform Auto's v4 fallback.
    public var canStartWithV3OnlyBackend: Bool {
        connectionAttemptOrder.first == .v3
    }

    /// Returns the other protocol only for Auto. This also covers a connector
    /// that is already on v4 and later encounters a path or protocol error.
    public func fallbackVersion(after attemptedVersion: NFSVersion) -> NFSVersion? {
        guard self == .auto else { return nil }

        switch attemptedVersion {
        case .v3: return .v4
        case .v4: return .v3
        case .auto: return nil
        }
    }

    /// Commits a fallback protocol only after its operation has succeeded.
    /// A failed candidate leaves the currently active protocol unchanged so a
    /// retry starts from the same deterministic state.
    public func versionAfterFallback(to candidateVersion: NFSVersion, succeeded: Bool) -> NFSVersion {
        succeeded ? candidateVersion : self
    }
}
