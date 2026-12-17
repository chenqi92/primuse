import Foundation

/// Supported SMB2/3 protocol dialects (SMB1/CIFS intentionally excluded).
public enum SMBDialect: UInt16, Sendable, Comparable, CaseIterable, CustomStringConvertible {
    case v2_0_2 = 0x0202
    case v2_1   = 0x0210
    case v3_0   = 0x0300
    case v3_0_2 = 0x0302
    case v3_1_1 = 0x0311

    public static func < (lhs: SMBDialect, rhs: SMBDialect) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var supportsMultiCredit: Bool {
        self >= .v2_1
    }

    public var supportsEncryption: Bool {
        self >= .v3_0
    }

    public var usesNegotiateContexts: Bool {
        self == .v3_1_1
    }

    public var description: String {
        switch self {
        case .v2_0_2: "SMB 2.0.2"
        case .v2_1:   "SMB 2.1"
        case .v3_0:   "SMB 3.0"
        case .v3_0_2: "SMB 3.0.2"
        case .v3_1_1: "SMB 3.1.1"
        }
    }
}

/// SMB2/3 wire command opcodes ([MS-SMB2] 2.2.1).
public enum SMBCommand: UInt16, Sendable {
    case negotiate       = 0x0000
    case sessionSetup    = 0x0001
    case logoff          = 0x0002
    case treeConnect     = 0x0003
    case treeDisconnect  = 0x0004
    case create          = 0x0005
    case close           = 0x0006
    case flush           = 0x0007
    case read            = 0x0008
    case write           = 0x0009
    case lock            = 0x000A
    case ioctl           = 0x000B
    case cancel          = 0x000C
    case echo            = 0x000D
    case queryDirectory  = 0x000E
    case changeNotify    = 0x000F
    case queryInfo       = 0x0010
    case setInfo         = 0x0011
    case oplockBreak     = 0x0012
}

/// SMB 3.x signing algorithm identifiers ([MS-SMB2] 2.2.3.1.7).
public enum SMBSigningAlgorithm: UInt16, Sendable, CustomStringConvertible {
    case hmacSHA256 = 0x0000
    case aes128CMAC = 0x0001
    case aes128GMAC = 0x0002

    public var description: String {
        switch self {
        case .hmacSHA256: "HMAC-SHA256"
        case .aes128CMAC: "AES-128-CMAC"
        case .aes128GMAC: "AES-128-GMAC"
        }
    }
}

/// SMB 3.x cipher identifiers ([MS-SMB2] 2.2.3.1.2).
public enum SMBCipher: UInt16, Sendable, CustomStringConvertible {
    case aes128CCM = 0x0001
    case aes128GCM = 0x0002
    case aes256CCM = 0x0003
    case aes256GCM = 0x0004

    public var keyByteCount: Int {
        switch self {
        case .aes128CCM, .aes128GCM: 16
        case .aes256CCM, .aes256GCM: 32
        }
    }

    public var nonceByteCount: Int {
        switch self {
        case .aes128CCM, .aes256CCM: 11
        case .aes128GCM, .aes256GCM: 12
        }
    }

    public var description: String {
        switch self {
        case .aes128CCM: "AES-128-CCM"
        case .aes128GCM: "AES-128-GCM"
        case .aes256CCM: "AES-256-CCM"
        case .aes256GCM: "AES-256-GCM"
        }
    }
}

/// Common NTSTATUS values used across SMB2/3 responses ([MS-ERREF] 2.3).
public struct NTStatus: RawRepresentable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let success                   = NTStatus(rawValue: 0x0000_0000)
    public static let pending                   = NTStatus(rawValue: 0x0000_0103)
    public static let notifyCleanup             = NTStatus(rawValue: 0x0000_010B)
    public static let notifyEnumDir             = NTStatus(rawValue: 0x0000_010C)
    public static let bufferOverflow            = NTStatus(rawValue: 0x8000_0005)
    public static let noMoreFiles               = NTStatus(rawValue: 0x8000_0006)
    public static let invalidParameter          = NTStatus(rawValue: 0xC000_000D)
    public static let noSuchFile                = NTStatus(rawValue: 0xC000_000F)
    public static let invalidDeviceRequest      = NTStatus(rawValue: 0xC000_0010)
    public static let endOfFile                 = NTStatus(rawValue: 0xC000_0011)
    public static let moreProcessingRequired    = NTStatus(rawValue: 0xC000_0016)
    public static let accessDenied              = NTStatus(rawValue: 0xC000_0022)
    public static let bufferTooSmall            = NTStatus(rawValue: 0xC000_0023)
    public static let objectNameInvalid         = NTStatus(rawValue: 0xC000_0033)
    public static let objectNameNotFound        = NTStatus(rawValue: 0xC000_0034)
    public static let objectNameCollision       = NTStatus(rawValue: 0xC000_0035)
    public static let objectPathInvalid         = NTStatus(rawValue: 0xC000_0039)
    public static let objectPathNotFound        = NTStatus(rawValue: 0xC000_003A)
    public static let sharingViolation          = NTStatus(rawValue: 0xC000_0043)
    public static let deletePending             = NTStatus(rawValue: 0xC000_0056)
    public static let logonFailure              = NTStatus(rawValue: 0xC000_006D)
    public static let accountRestriction        = NTStatus(rawValue: 0xC000_006E)
    public static let wrongPassword             = NTStatus(rawValue: 0xC000_006A)
    public static let insufficientResources     = NTStatus(rawValue: 0xC000_009A)
    public static let mediaWriteProtected       = NTStatus(rawValue: 0xC000_00A2)
    public static let fileIsADirectory          = NTStatus(rawValue: 0xC000_00BA)
    public static let notSupported              = NTStatus(rawValue: 0xC000_00BB)
    public static let networkNameDeleted        = NTStatus(rawValue: 0xC000_00C9)
    public static let badNetworkName            = NTStatus(rawValue: 0xC000_00CC)
    public static let directoryNotEmpty         = NTStatus(rawValue: 0xC000_0101)
    public static let notADirectory             = NTStatus(rawValue: 0xC000_0103)
    public static let cancelled                 = NTStatus(rawValue: 0xC000_0120)
    public static let fileClosed                = NTStatus(rawValue: 0xC000_0128)
    public static let connectionDisconnecting   = NTStatus(rawValue: 0xC000_023A)
    public static let connectionReset           = NTStatus(rawValue: 0xC000_020D)
    public static let userSessionDeleted        = NTStatus(rawValue: 0xC000_0203)
    public static let networkSessionExpired     = NTStatus(rawValue: 0xC000_035C)

    public var isSuccess: Bool {
        rawValue == 0
    }

    public var isTransientSessionDrop: Bool {
        switch self {
        case .networkNameDeleted, .userSessionDeleted, .networkSessionExpired,
             .connectionDisconnecting, .connectionReset:
            true
        default:
            false
        }
    }

    public var description: String {
        String(format: "0x%08X", rawValue)
    }
}

/// 16-byte SMB2 file handle (8-byte persistent + 8-byte volatile).
public struct SMBFileID: Equatable, Hashable, Sendable {
    public let persistent: UInt64
    public let volatile: UInt64

    public init(persistent: UInt64, volatile: UInt64) {
        self.persistent = persistent
        self.volatile = volatile
    }

    /// Sentinel FileId used by related compound requests ([MS-SMB2] 3.2.4.1.4).
    public static let compoundRelated = SMBFileID(
        persistent: 0xFFFF_FFFF_FFFF_FFFF,
        volatile: 0xFFFF_FFFF_FFFF_FFFF
    )
}

/// Typed SMBKit error conforming to `CustomNSError` for seamless POSIX/Cocoa recovery compatibility.
public enum SMBError: Error, LocalizedError, CustomNSError, Sendable, Equatable {
    case invalidConfiguration(String)
    case malformedPacket(String)
    case protocolViolation(String)
    case authenticationFailed(NTStatus)
    case signatureVerificationFailed
    case encryptionFailed(String)
    case serverStatus(NTStatus, command: SMBCommand)
    case transportClosed
    case transportError(String, posixCode: Int32?)
    case timeout
    case cancelled
    case unsupportedFeature(String)

    public static var errorDomain: String { NSPOSIXErrorDomain }

    public var errorCode: Int {
        switch self {
        case .invalidConfiguration:
            Int(EINVAL)
        case .malformedPacket, .protocolViolation, .encryptionFailed:
            Int(EPROTO)
        case .authenticationFailed, .signatureVerificationFailed:
            Int(EACCES)
        case .transportClosed:
            Int(ENOTCONN)
        case .transportError(_, let code):
            Int(code ?? EIO)
        case .timeout:
            Int(ETIMEDOUT)
        case .cancelled:
            Int(ECANCELED)
        case .unsupportedFeature:
            Int(ENOTSUP)
        case .serverStatus(let status, _):
            switch status {
            case .noSuchFile, .objectNameNotFound, .objectPathNotFound, .badNetworkName:
                Int(ENOENT)
            case .objectNameCollision:
                Int(EEXIST)
            case .accessDenied, .logonFailure, .wrongPassword, .accountRestriction, .sharingViolation:
                Int(EACCES)
            case .mediaWriteProtected:
                Int(EROFS)
            case .fileIsADirectory:
                Int(EISDIR)
            case .notADirectory:
                Int(ENOTDIR)
            case .directoryNotEmpty:
                Int(ENOTEMPTY)
            case .invalidParameter, .objectNameInvalid, .objectPathInvalid:
                Int(EINVAL)
            case .insufficientResources:
                Int(ENOMEM)
            case .notSupported, .invalidDeviceRequest:
                Int(ENOTSUP)
            case .cancelled:
                Int(ECANCELED)
            case .networkNameDeleted, .userSessionDeleted, .networkSessionExpired,
                 .connectionDisconnecting, .connectionReset:
                Int(ECONNRESET)
            default:
                Int(EIO)
            }
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let msg): "Invalid SMB configuration: \(msg)"
        case .malformedPacket(let msg): "Malformed SMB packet: \(msg)"
        case .protocolViolation(let msg): "SMB protocol violation: \(msg)"
        case .authenticationFailed(let status): "SMB authentication failed (\(status))"
        case .signatureVerificationFailed: "SMB message signature verification failed"
        case .encryptionFailed(let msg): "SMB encryption error: \(msg)"
        case .serverStatus(let status, let cmd): "SMB \(cmd) failed with NTSTATUS \(status)"
        case .transportClosed: "SMB connection is closed"
        case .transportError(let msg, _): "SMB transport error: \(msg)"
        case .timeout: "SMB request timed out"
        case .cancelled: "SMB request was cancelled"
        case .unsupportedFeature(let msg): "Unsupported SMB feature: \(msg)"
        }
    }
}

/// Share entry returned by `SRVSVC` `NetShareEnumAll`.
public struct SMBShareInfo: Equatable, Hashable, Sendable {
    public enum ShareKind: UInt32, Sendable {
        case disk    = 0
        case print   = 1
        case device  = 2
        case ipc     = 3
        case unknown = 0xFFFF
    }

    public let name: String
    public let kind: ShareKind
    public let isSpecialOrHidden: Bool
    public let comment: String

    public init(name: String, kind: ShareKind, isSpecialOrHidden: Bool, comment: String) {
        self.name = name
        self.kind = kind
        self.isSpecialOrHidden = isSpecialOrHidden
        self.comment = comment
    }
}

/// File or directory metadata returned by `attributesOfItem` and `listDirectory`.
public struct SMBFileAttributes: Equatable, Sendable {
    public let size: Int64
    public let allocationSize: Int64
    public let isDirectory: Bool
    public let isReadOnly: Bool
    public let isHidden: Bool
    public let isSymbolicLink: Bool
    public let creationDate: Date
    public let modificationDate: Date
    public let accessDate: Date
    public let changeDate: Date
    public let rawAttributes: UInt32

    public init(
        size: Int64,
        allocationSize: Int64,
        isDirectory: Bool,
        isReadOnly: Bool,
        isHidden: Bool,
        isSymbolicLink: Bool = false,
        creationDate: Date,
        modificationDate: Date,
        accessDate: Date,
        changeDate: Date,
        rawAttributes: UInt32
    ) {
        self.size = size
        self.allocationSize = allocationSize
        self.isDirectory = isDirectory
        self.isReadOnly = isReadOnly
        self.isHidden = isHidden
        self.isSymbolicLink = isSymbolicLink
        self.creationDate = creationDate
        self.modificationDate = modificationDate
        self.accessDate = accessDate
        self.changeDate = changeDate
        self.rawAttributes = rawAttributes
    }
}

/// Single entry inside an enumerated SMB directory.
public struct SMBDirectoryEntry: Equatable, Sendable {
    public let name: String
    public let path: String
    public let attributes: SMBFileAttributes

    public var isDirectory: Bool { attributes.isDirectory }
    public var size: Int64 { attributes.size }
    public var modificationDate: Date { attributes.modificationDate }

    public init(name: String, path: String, attributes: SMBFileAttributes) {
        self.name = name
        self.path = path
        self.attributes = attributes
    }
}

/// Directory change event emitted by `SMB2_CHANGE_NOTIFY`.
public struct SMBChangeEvent: Equatable, Sendable {
    public enum Action: UInt32, Sendable {
        case added            = 0x0000_0001
        case removed          = 0x0000_0002
        case modified         = 0x0000_0003
        case renamedOldName   = 0x0000_0004
        case renamedNewName   = 0x0000_0005
        case addedStream      = 0x0000_0006
        case removedStream    = 0x0000_0007
        case modifiedStream   = 0x0000_0008
    }

    public let action: Action
    public let relativePath: String

    public init(action: Action, relativePath: String) {
        self.action = action
        self.relativePath = relativePath
    }
}

/// Credentials used to authenticate an SMB session.
public struct SMBCredential: Sendable, Equatable {
    public let username: String
    public let password: String
    public let domain: String
    public let workstation: String
    public let isGuest: Bool

    public init(
        username: String,
        password: String,
        domain: String = "",
        workstation: String = "SMBKIT"
    ) {
        var parsedDomain = domain.trimmingCharacters(in: .whitespacesAndNewlines)
        var parsedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)

        if parsedDomain.isEmpty, !parsedUser.isEmpty {
            let semiParts = parsedUser.components(separatedBy: ";")
            if semiParts.count == 2, !semiParts[0].isEmpty, !semiParts[1].isEmpty {
                parsedDomain = semiParts[0]
                parsedUser = semiParts[1]
            } else {
                let slashParts = parsedUser.components(separatedBy: "\\")
                if slashParts.count == 2, !slashParts[0].isEmpty, !slashParts[1].isEmpty {
                    parsedDomain = slashParts[0]
                    parsedUser = slashParts[1]
                }
            }
        }

        if parsedUser.isEmpty && password.isEmpty {
            self.username = ""
            self.password = ""
            self.isGuest = true
        } else if parsedUser.lowercased() == "guest" && password.isEmpty {
            self.username = "guest"
            self.password = ""
            self.isGuest = true
        } else {
            self.username = parsedUser
            self.password = password
            self.isGuest = false
        }
        self.domain = parsedDomain
        self.workstation = workstation
    }

    public static let guest = SMBCredential(username: "", password: "")
}

/// Authentication mechanism preference for `SMB2_SESSION_SETUP`.
public enum SMBAuthenticationPreference: Sendable, Equatable {
    /// Automatically uses Kerberos (`GSS.framework`) when connecting to a qualified hostname with realm/ticket,
    /// falling back transparently to NTLMv2 when no KDC/ticket is available or when connecting by IP literal.
    case automatic
    /// Forces Kerberos (`krb5` SPNEGO) authentication without NTLMv2 fallback.
    case kerberosOnly
    /// Uses pure-Swift NTLMv2 (or Guest when credentials are empty/guest).
    case ntlmv2Only
}

/// Configuration for `SMBClient` / `SMBConnection`.
public struct SMBClientConfiguration: Sendable {
    public var host: String
    public var port: UInt16
    public var credential: SMBCredential
    public var authentication: SMBAuthenticationPreference
    public var kerberosServerPrincipalHost: String?
    public var allowedDialects: [SMBDialect]
    public var requireSigning: Bool
    public var requireEncryption: Bool
    public var enableAppleExtensions: Bool
    public var targetCreditWindow: UInt16
    public var maxPipelineConcurrency: Int
    public var preferredChunkSize: Int
    public var requestTimeout: Duration

    public init(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        authentication: SMBAuthenticationPreference = .automatic,
        kerberosServerPrincipalHost: String? = nil,
        allowedDialects: [SMBDialect] = [.v2_0_2, .v2_1, .v3_0, .v3_0_2, .v3_1_1],
        requireSigning: Bool = false,
        requireEncryption: Bool = false,
        enableAppleExtensions: Bool = true,
        targetCreditWindow: UInt16 = 128,
        maxPipelineConcurrency: Int = 6,
        preferredChunkSize: Int = 1_048_576,
        requestTimeout: Duration = .seconds(25)
    ) {
        self.host = host
        self.port = port
        self.credential = credential
        self.authentication = authentication
        self.kerberosServerPrincipalHost = kerberosServerPrincipalHost
        self.allowedDialects = allowedDialects.sorted()
        self.requireSigning = requireSigning
        self.requireEncryption = requireEncryption
        self.enableAppleExtensions = enableAppleExtensions
        self.targetCreditWindow = max(16, targetCreditWindow)
        self.maxPipelineConcurrency = max(1, maxPipelineConcurrency)
        self.preferredChunkSize = max(65_536, preferredChunkSize)
        self.requestTimeout = requestTimeout
    }
}

/// Negotiated session & connection parameters exposed for diagnostics and testing.
public struct SMBNegotiatedSessionInfo: Sendable, Equatable {
    public let dialect: SMBDialect
    public let authenticationMechanism: String
    public let signingAlgorithm: SMBSigningAlgorithm
    public let cipher: SMBCipher?
    public let isSigningRequired: Bool
    public let isSessionEncrypted: Bool
    public let isGuest: Bool
    public let maxTransactSize: UInt32
    public let maxReadSize: UInt32
    public let maxWriteSize: UInt32
    public let serverGUID: UUID
}
