import Darwin
import Foundation

/// Supported NFS protocol versions.
public enum NFSProtocolVersion: Sendable, Equatable {
    case v3
    case v4
}

/// RPCSEC_GSS Kerberos security service level (RFC 2203 / RFC 2623).
public enum NFSKerberosSecurity: String, Sendable, Codable, Equatable, CaseIterable {
    /// Automatically negotiates from server's `MOUNT` `auth_flavors` or NFSv4 `SECINFO` (`krb5p`, `krb5i`, `krb5`).
    case auto
    /// Kerberos v5 authentication with RPC header MIC (`rpc_gss_svc_none = 1`, pseudo-flavor `390003`).
    case krb5
    /// Kerberos v5 authentication + XDR argument/reply MIC integrity (`rpc_gss_svc_integrity = 2`, pseudo-flavor `390004`).
    case krb5i
    /// Kerberos v5 authentication + XDR argument/reply GSS Wrap encryption (`rpc_gss_svc_privacy = 3`, pseudo-flavor `390005`).
    case krb5p
}

/// Optional Kerberos v5 credentials for enterprise `RPCSEC_GSS` NFSv3 and NFSv4 shares.
public struct NFSKerberosCredentials: Sendable, Equatable {
    /// Client principal (`"user@REALM"` or `"user"` with `realm`; empty uses system `GSS.framework` cache on macOS/iOS).
    public var principal: String
    /// Kerberos password (empty uses system `GSS.framework` credential cache on macOS/iOS when available).
    public var password: String
    /// Optional explicit Kerberos realm (e.g. `"EXAMPLE.COM"`).
    public var realm: String?
    /// Optional explicit KDC hostname or IP (defaults to `/etc/krb5.conf` realm KDC or NFS server `host`).
    public var kdcHost: String?
    /// Optional explicit KDC TCP port (defaults to `/etc/krb5.conf` realm KDC port or `88`).
    public var kdcPort: UInt16?
    /// Optional service hostname in `nfs/<serviceHost>@<REALM>` (defaults to NFS server `host`).
    public var serviceHost: String?
    /// Requested `RPCSEC_GSS` protection level (defaults to `.auto`).
    public var security: NFSKerberosSecurity

    public init(
        principal: String = "",
        password: String = "",
        realm: String? = nil,
        kdcHost: String? = nil,
        kdcPort: UInt16? = nil,
        serviceHost: String? = nil,
        security: NFSKerberosSecurity = .auto
    ) {
        self.principal = principal
        self.password = password
        self.realm = realm
        self.kdcHost = kdcHost
        self.kdcPort = kdcPort
        self.serviceHost = serviceHost
        self.security = security
    }
}

/// Typed NFSKit error conforming to `CustomNSError` (`NSPOSIXErrorDomain`) for seamless POSIX error recovery.
public enum NFSError: Error, LocalizedError, CustomNSError, Sendable, Equatable {
    case invalidConfiguration(String)
    case malformedPacket(String)
    case rpcFailure(String)
    case rpcAuthError(UInt32)
    case mountStatus(UInt32, detail: String)
    case nfs3Status(UInt32, operation: String)
    case nfs4Status(UInt32, operation: String)
    case transportClosed
    case transportError(String, posixCode: Int32?)
    case timeout(String)
    case cancelled
    case notConnected

    public static var errorDomain: String { NSPOSIXErrorDomain }

    public var errorCode: Int {
        switch self {
        case .invalidConfiguration:
            Int(EINVAL)
        case .malformedPacket, .rpcFailure:
            Int(EPROTO)
        case .rpcAuthError:
            Int(EACCES)
        case .transportClosed, .notConnected:
            Int(ENOTCONN)
        case .transportError(_, let code):
            Int(code ?? EIO)
        case .timeout:
            Int(ETIMEDOUT)
        case .cancelled:
            Int(ECANCELED)
        case .mountStatus(let code, _):
            Self.mapMountOrNFS3StatusToErrno(code)
        case .nfs3Status(let code, _):
            Self.mapMountOrNFS3StatusToErrno(code)
        case .nfs4Status(let code, _):
            Self.mapNFS4StatusToErrno(code)
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let msg):
            "Invalid NFS configuration: \(msg)"
        case .malformedPacket(let msg):
            "Malformed NFS/XDR packet: \(msg)"
        case .rpcFailure(let msg):
            "ONC RPC failure: \(msg)"
        case .rpcAuthError(let stat):
            "RPC authentication rejected (auth_stat=\(stat))"
        case .mountStatus(let code, let detail):
            "NFS MOUNT failed (\(code)): \(detail)"
        case .nfs3Status(let code, let op):
            "NFSv3 \(op) failed (status \(code), errno \(Self.mapMountOrNFS3StatusToErrno(code)))"
        case .nfs4Status(let code, let op):
            "NFSv4 \(op) failed (status \(code), errno \(Self.mapNFS4StatusToErrno(code)))"
        case .transportClosed:
            "NFS TCP connection closed"
        case .transportError(let msg, _):
            "NFS transport error: \(msg)"
        case .timeout(let op):
            "NFS \(op) timed out"
        case .cancelled:
            "NFS request cancelled"
        case .notConnected:
            "NFS share is not connected"
        }
    }

    public var isStaleHandleOrState: Bool {
        switch self {
        case .nfs3Status(70, _):
            true
        case .nfs4Status(let code, _):
            // STALE(70), EXPIRED(10011), BAD_STATEID(10025), OLD_STATEID(10024),
            // STALE_CLIENTID(10022), STALE_STATEID(10023), BADSESSION(10052), DEADSESSION(10078)
            [70, 10011, 10022, 10023, 10024, 10025, 10052, 10078].contains(code)
        default:
            false
        }
    }

    private static func mapMountOrNFS3StatusToErrno(_ status: UInt32) -> Int {
        switch status {
        case 1: Int(EPERM)
        case 2: Int(ENOENT)
        case 5: Int(EIO)
        case 6: Int(ENXIO)
        case 13: Int(EACCES)
        case 17: Int(EEXIST)
        case 18: Int(EXDEV)
        case 19: Int(ENODEV)
        case 20: Int(ENOTDIR)
        case 21: Int(EISDIR)
        case 22: Int(EINVAL)
        case 27: Int(EFBIG)
        case 28: Int(ENOSPC)
        case 30: Int(EROFS)
        case 31: Int(EMLINK)
        case 63: Int(ENAMETOOLONG)
        case 66: Int(ENOTEMPTY)
        case 69: Int(EDQUOT)
        case 70: Int(ESTALE)
        case 10001, 10006: Int(EINVAL)
        case 10004, 10005: Int(ENOTSUP)
        case 10008: Int(EAGAIN) // NFS3ERR_JUKEBOX
        default: Int(EIO)
        }
    }

    private static func mapNFS4StatusToErrno(_ status: UInt32) -> Int {
        switch status {
        case 1: Int(EPERM)
        case 2: Int(ENOENT)
        case 5: Int(EIO)
        case 6: Int(ENXIO)
        case 13, 10016: Int(EACCES) // 13 = ACCES, 10016 = WRONGSEC
        case 10029: Int(EINVAL) // 10029 = BADNAME
        case 17: Int(EEXIST)
        case 18: Int(EXDEV)
        case 20, 10044: Int(ENOTDIR) // 10044 = SYMLINK during LOOKUP
        case 21: Int(EISDIR)
        case 22, 10014: Int(EINVAL)
        case 27: Int(EFBIG)
        case 28: Int(ENOSPC)
        case 30: Int(EROFS)
        case 31: Int(EMLINK)
        case 63: Int(ENAMETOOLONG)
        case 66: Int(ENOTEMPTY)
        case 69: Int(EDQUOT)
        case 70: Int(ESTALE)
        case 10004: Int(ENOTSUP)
        case 10008, 10013: Int(EAGAIN) // DELAY / GRACE
        case 10011, 10022, 10023, 10024, 10025, 10052, 10078: Int(ECONNRESET)
        default: Int(EIO)
        }
    }
}

/// NFS file type values unified across NFSv3 (`ftype3`) and NFSv4 (`nfs_ftype4`).
public enum NFSFileType: UInt32, Sendable, Equatable {
    case regular   = 1
    case directory = 2
    case block     = 3
    case character = 4
    case symlink   = 5
    case socket    = 6
    case fifo      = 7
    case unknown   = 0
}

/// File attributes returned by NFSv3 `fattr3` or NFSv4 `GETATTR`.
public struct NFSFileAttributes: Sendable, Equatable {
    public let type: NFSFileType
    public let mode: UInt32
    public let uid: UInt32
    public let gid: UInt32
    public let size: UInt64
    public let fileID: UInt64
    public let mtimeSeconds: Int
    public let mtimeNanoseconds: UInt32
    public let ctimeSeconds: Int
    public let ctimeNanoseconds: UInt32

    public init(
        type: NFSFileType,
        mode: UInt32,
        uid: UInt32,
        gid: UInt32,
        size: UInt64,
        fileID: UInt64 = 0,
        mtimeSeconds: Int,
        mtimeNanoseconds: UInt32,
        ctimeSeconds: Int = 0,
        ctimeNanoseconds: UInt32 = 0
    ) {
        self.type = type
        self.mode = mode
        self.uid = uid
        self.gid = gid
        self.size = size
        self.fileID = fileID
        self.mtimeSeconds = mtimeSeconds
        self.mtimeNanoseconds = mtimeNanoseconds
        self.ctimeSeconds = ctimeSeconds
        self.ctimeNanoseconds = ctimeNanoseconds
    }

    public var isDirectory: Bool {
        type == .directory || (mode & UInt32(S_IFMT)) == UInt32(S_IFDIR)
    }

    public var mtimeMicroseconds: Int {
        Int(mtimeNanoseconds / 1_000)
    }

    public var modificationDate: Date? {
        guard mtimeSeconds > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(mtimeSeconds) + TimeInterval(mtimeNanoseconds) / 1_000_000_000)
    }
}

/// Directory entry returned by `NFSClient.listDirectory`.
/// Preserves exact `mtimeSeconds`, `mtimeNanoseconds`, and `mtimeMicroseconds` fields so
/// `NFSv3EntryDatePolicy` and existing scan revisions remain bit-for-bit compatible.
public struct NFSDirectoryEntry: Sendable, Equatable {
    public let name: String
    public let type: NFSFileType
    public let mode: UInt32
    public let size: UInt64
    public let mtimeSeconds: Int
    public let mtimeNanoseconds: UInt32
    public let ctimeSeconds: Int
    public let ctimeNanoseconds: UInt32

    public init(
        name: String,
        type: NFSFileType,
        mode: UInt32,
        size: UInt64,
        mtimeSeconds: Int,
        mtimeNanoseconds: UInt32,
        ctimeSeconds: Int = 0,
        ctimeNanoseconds: UInt32 = 0
    ) {
        self.name = name
        self.type = type
        self.mode = mode
        self.size = size
        self.mtimeSeconds = mtimeSeconds
        self.mtimeNanoseconds = mtimeNanoseconds
        self.ctimeSeconds = ctimeSeconds
        self.ctimeNanoseconds = ctimeNanoseconds
    }

    public var mtimeMicroseconds: Int {
        Int(mtimeNanoseconds / 1_000)
    }

    /// True when the entry type is `NF3DIR` / `NF4DIR` (`2`).
    public var isNFS3Directory: Bool {
        type == .directory
    }

    /// True when POSIX mode bits report `S_IFDIR`.
    public var isModeDirectory: Bool {
        (mode & UInt32(S_IFMT)) == UInt32(S_IFDIR)
    }

    public var isDirectory: Bool {
        isNFS3Directory || isModeDirectory
    }
}
