import Darwin
import Foundation

/// SFTP status codes (`draft-ietf-secsh-filexfer-02` §7 + v4..v6 extensions).
public enum SFTPStatusCode: UInt32, Sendable, Equatable {
    case ok = 0
    case eof = 1
    case noSuchFile = 2
    case permissionDenied = 3
    case failure = 4
    case badMessage = 5
    case noConnection = 6
    case connectionLost = 7
    case opUnsupported = 8
    case invalidHandle = 9
    case noSuchPath = 10
    case fileAlreadyExists = 11
    case writeProtect = 12
    case noMedia = 13
    case unknown = 0xFFFF_FFFF

    public init(wireValue: UInt32) {
        self = SFTPStatusCode(rawValue: wireValue) ?? .unknown
    }
}

/// Structured SFTP `SSH_FXP_STATUS` error bridging cleanly to `NSPOSIXErrorDomain`.
public struct SFTPStatusError: Error, Sendable, Equatable, CustomNSError, LocalizedError {
    public static let errorDomain = NSPOSIXErrorDomain

    public let code: SFTPStatusCode
    public let rawStatusCode: UInt32
    public let message: String
    public let languageTag: String

    /// Alias matching legacy `SFTPMessage.Status.errorCode` call sites.
    public var errorCode: SFTPStatusCode { code }

    public init(
        code: SFTPStatusCode,
        rawStatusCode: UInt32? = nil,
        message: String = "",
        languageTag: String = "en"
    ) {
        self.code = code
        self.rawStatusCode = rawStatusCode ?? code.rawValue
        self.message = message
        self.languageTag = languageTag
    }

    public var errorCodeNumber: Int32 {
        switch code {
        case .ok: return 0
        case .eof: return EIO
        case .noSuchFile, .noSuchPath: return ENOENT
        case .permissionDenied: return EACCES
        case .fileAlreadyExists: return EEXIST
        case .writeProtect: return EROFS
        case .opUnsupported: return ENOTSUP
        case .invalidHandle: return EBADF
        case .badMessage: return EINVAL
        case .noConnection, .connectionLost: return ENOTCONN
        case .noMedia, .failure, .unknown: return EIO
        }
    }

    public var errorUserInfo: [String: Any] {
        [NSLocalizedDescriptionKey: errorDescription ?? "SFTP status \(rawStatusCode)"]
    }

    // CustomNSError integer code
    public var _code: Int { Int(errorCodeNumber) }

    public var errorDescription: String? {
        message.isEmpty ? "SFTP error (\(code), status=\(rawStatusCode))" : message
    }
}

/// SSH transport, authentication, key parsing, and channel lifecycle errors.
public enum SFTPError: Error, Sendable, Equatable, CustomNSError, LocalizedError {
    public static let errorDomain = NSPOSIXErrorDomain

    case invalidConfiguration(String)
    case authenticationFailed
    case hostKeyMismatch(host: String, port: Int, expected: String, actual: String)
    case keyExchangeFailed(String)
    case unsupportedKeyFormat(String)
    case invalidPassphrase
    case protocolError(String)
    case transportError(String, posixCode: Int32)
    case channelClosed
    case timeout

    public var errorCode: Int {
        switch self {
        case .invalidConfiguration, .unsupportedKeyFormat:
            return Int(EINVAL)
        case .authenticationFailed, .invalidPassphrase, .hostKeyMismatch:
            return Int(EACCES)
        case .keyExchangeFailed, .protocolError:
            return Int(EPROTO)
        case .transportError(_, let code):
            return Int(code)
        case .channelClosed:
            return Int(ENOTCONN)
        case .timeout:
            return Int(ETIMEDOUT)
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let msg):
            return msg
        case .authenticationFailed:
            return "SSH authentication failed"
        case .hostKeyMismatch(let host, let port, _, _):
            return "SSH host key changed for \(host):\(port)"
        case .keyExchangeFailed(let msg):
            return "SSH key exchange failed: \(msg)"
        case .unsupportedKeyFormat(let msg):
            return msg
        case .invalidPassphrase:
            return "Incorrect passphrase for encrypted SSH private key"
        case .protocolError(let msg):
            return "SSH/SFTP protocol error: \(msg)"
        case .transportError(let msg, _):
            return msg
        case .channelClosed:
            return "SSH channel closed"
        case .timeout:
            return "SSH/SFTP request timed out"
        }
    }

    public var errorUserInfo: [String: Any] {
        [NSLocalizedDescriptionKey: errorDescription ?? "SFTP error"]
    }

    public var isConnectionLevelFailure: Bool {
        switch self {
        case .transportError, .channelClosed, .timeout, .protocolError:
            return true
        case .invalidConfiguration, .authenticationFailed, .hostKeyMismatch,
             .keyExchangeFailed, .unsupportedKeyFormat, .invalidPassphrase:
            return false
        }
    }
}

/// SFTP v3 `ATTRS` structure (`SSH_FILEXFER_ATTR_*`).
public struct SFTPFileAttributes: Sendable, Equatable {
    public static let flagSize: UInt32        = 0x0000_0001
    public static let flagUIDGID: UInt32      = 0x0000_0002
    public static let flagPermissions: UInt32 = 0x0000_0004
    public static let flagAcModTime: UInt32   = 0x0000_0008
    public static let flagExtended: UInt32    = 0x8000_0000

    public var size: UInt64?
    public var uid: UInt32?
    public var gid: UInt32?
    public var permissions: UInt32?
    public var accessTime: Date?
    public var modificationTime: Date?

    public init(
        size: UInt64? = nil,
        uid: UInt32? = nil,
        gid: UInt32? = nil,
        permissions: UInt32? = nil,
        accessTime: Date? = nil,
        modificationTime: Date? = nil
    ) {
        self.size = size
        self.uid = uid
        self.gid = gid
        self.permissions = permissions
        self.accessTime = accessTime
        self.modificationTime = modificationTime
    }

    public var isDirectory: Bool {
        guard let permissions else { return false }
        return (permissions & 0o170000) == 0o040000
    }

    public var isRegularFile: Bool {
        guard let permissions else { return false }
        return (permissions & 0o170000) == 0o100000
    }

    public var isSymlink: Bool {
        guard let permissions else { return false }
        return (permissions & 0o170000) == 0o120000
    }

    public func encode(into w: inout SSHWriter) {
        var flags: UInt32 = 0
        if size != nil { flags |= Self.flagSize }
        if uid != nil && gid != nil { flags |= Self.flagUIDGID }
        if permissions != nil { flags |= Self.flagPermissions }
        if accessTime != nil || modificationTime != nil { flags |= Self.flagAcModTime }

        w.writeUInt32(flags)
        if let size { w.writeUInt64(size) }
        if let uid, let gid {
            w.writeUInt32(uid)
            w.writeUInt32(gid)
        }
        if let permissions { w.writeUInt32(permissions) }
        if accessTime != nil || modificationTime != nil {
            let at = UInt32(clamping: Int64((accessTime ?? modificationTime ?? Date()).timeIntervalSince1970))
            let mt = UInt32(clamping: Int64((modificationTime ?? accessTime ?? Date()).timeIntervalSince1970))
            w.writeUInt32(at)
            w.writeUInt32(mt)
        }
    }

    public static func decode(from r: inout SSHReader) throws -> SFTPFileAttributes {
        let flags = try r.readUInt32()
        var attrs = SFTPFileAttributes()
        if (flags & flagSize) != 0 {
            attrs.size = try r.readUInt64()
        }
        if (flags & flagUIDGID) != 0 {
            attrs.uid = try r.readUInt32()
            attrs.gid = try r.readUInt32()
        }
        if (flags & flagPermissions) != 0 {
            attrs.permissions = try r.readUInt32()
        }
        if (flags & flagAcModTime) != 0 {
            let atime = try r.readUInt32()
            let mtime = try r.readUInt32()
            attrs.accessTime = Date(timeIntervalSince1970: TimeInterval(atime))
            attrs.modificationTime = Date(timeIntervalSince1970: TimeInterval(mtime))
        }
        if (flags & flagExtended) != 0 {
            let extCount = try r.readUInt32()
            for _ in 0..<min(extCount, 256) {
                _ = try r.readDataString(maxLength: 65_536)
                _ = try r.readDataString(maxLength: 65_536)
            }
        }
        return attrs
    }
}

/// Directory entry decoded from `SSH_FXP_NAME`.
public struct SFTPDirectoryEntry: Sendable, Equatable {
    public let filename: String
    public let longname: String
    public let attributes: SFTPFileAttributes

    public init(filename: String, longname: String, attributes: SFTPFileAttributes) {
        self.filename = filename
        self.longname = longname
        self.attributes = attributes
    }

    /// Checks `S_IFMT` (`0o170000 == 0o040000`) first so sockets (`0o140000`) are never misclassified as directories,
    /// falling back to `longname.hasPrefix("d")` only when `permissions` is omitted.
    public var isDirectory: Bool {
        if let permissions = attributes.permissions {
            return (permissions & 0o170000) == 0o040000
        }
        return longname.hasPrefix("d")
    }
}

/// SFTP v3 file open bitmask (`SSH_FXF_*`).
public struct SFTPOpenFlags: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let read     = SFTPOpenFlags(rawValue: 0x0000_0001)
    public static let write    = SFTPOpenFlags(rawValue: 0x0000_0002)
    public static let append   = SFTPOpenFlags(rawValue: 0x0000_0004)
    public static let create   = SFTPOpenFlags(rawValue: 0x0000_0008)
    public static let truncate = SFTPOpenFlags(rawValue: 0x0000_0010)
    public static let exclude  = SFTPOpenFlags(rawValue: 0x0000_0020)
}

/// Cipher ordering preference for SSH transport negotiation.
public enum SFTPCipherPreference: Sendable, Equatable {
    /// Advertises AES-GCM first followed by AES-CTR + HMAC-SHA2 (automatically negotiates with both OpenSSH and Dropbear in 1 handshake).
    case automatic
    /// Advertises AES-128/192/256-CTR ahead of AES-GCM (for forced CTR testing or legacy appliances).
    case preferAESCTR
}

/// Policy controlling whether RFC 9142-deprecated legacy SSH algorithms (`diffie-hellman-group14-sha1`,
/// `diffie-hellman-group1-sha1`, `diffie-hellman-group-exchange-*`, `aes*-cbc`, `3des-cbc`, `hmac-sha1`, `ssh-rsa`, `ssh-dss`)
/// are offered on demand when connecting to 15+ year old heterogeneous routers or NAS appliances.
public enum SFTPLegacyAlgorithmPolicy: Sendable, Equatable {
    /// Default: offers strictly modern RFC 9142 / 8268 / 8332 algorithms on the initial handshake so modern servers
    /// never see weak algorithms; automatically retries once with legacy algorithms appended ONLY if the initial KEX negotiation fails.
    case modernWithLegacyFallback
    /// Rejects servers that do not support modern RFC 9142 / 8268 / 8332 algorithms without retrying.
    case strictModernOnly
    /// Includes legacy algorithms at lowest priority on the first handshake attempt.
    case legacyEnabled
}

/// Algorithms negotiated during SSH key exchange, exposed for diagnostics and test verification.
public struct SSHNegotiatedAlgorithms: Sendable, Equatable {
    public let kex: String
    public let hostKey: String
    public let cipherClientToServer: String
    public let cipherServerToClient: String
    public let macClientToServer: String
    public let macServerToClient: String
    public let usedLegacyFallback: Bool

    public init(
        kex: String,
        hostKey: String,
        cipherClientToServer: String,
        cipherServerToClient: String,
        macClientToServer: String,
        macServerToClient: String,
        usedLegacyFallback: Bool
    ) {
        self.kex = kex
        self.hostKey = hostKey
        self.cipherClientToServer = cipherClientToServer
        self.cipherServerToClient = cipherServerToClient
        self.macClientToServer = macClientToServer
        self.macServerToClient = macServerToClient
        self.usedLegacyFallback = usedLegacyFallback
    }
}
