import Foundation
import NFSKit
import PrimuseKit

/// 纯 Swift 6 NFS 会话封装，供 iPhone、Mac（`NFSClientBackend`）和 Apple TV（`NFSByteReader`、`TVNFSLister`）共用。
///
/// 底层使用内嵌的 `Vendor/NFSKit`（异步 ONC RPC / XDR 与 XID 多路复用流水线），支持立即响应 Swift `Task` 取消，
/// 不再依赖 C `libnfs` 同步 `poll` 循环。目录项原始字段与历史修订值算法完全对齐，避免已扫描曲目被误判为变更。
final class LibNFSSession: Sendable {
    enum Version: Sendable {
        case v3
        case v4
    }

    struct Configuration: Sendable {
        var host: String
        var port: Int?
        var mountPort: Int?
        var version: Version
        var timeout: TimeInterval
        var kerberos: NFSKerberosCredentials?

        init(
            host: String,
            port: Int?,
            mountPort: Int? = nil,
            version: Version,
            timeout: TimeInterval,
            kerberos: NFSKerberosCredentials? = nil
        ) {
            self.host = host
            self.port = port
            self.mountPort = mountPort
            self.version = version
            self.timeout = timeout
            self.kerberos = kerberos
        }
    }

    struct DirectoryEntry: Sendable {
        let name: String
        let type: UInt32
        let mode: UInt32
        let size: UInt64
        let mtimeSeconds: Int
        let mtimeMicroseconds: Int
        let mtimeNanoseconds: UInt32
        let ctimeSeconds: Int
        let ctimeNanoseconds: UInt32

        var isNFS3Directory: Bool { type == NFSFileType.directory.rawValue }
        var isModeDirectory: Bool { (mode & 0o170000) == 0o040000 }
    }

    let configuration: Configuration
    private let client: NFSClient

    init(configuration: Configuration, label: String) {
        _ = label
        self.configuration = configuration
        self.client = NFSClient(configuration: .init(
            host: configuration.host,
            port: configuration.version == .v4 ? configuration.port : (configuration.mountPort != nil ? configuration.port : nil),
            mountPort: configuration.version == .v3 ? configuration.mountPort : nil,
            version: configuration.version == .v4 ? .v4 : .v3,
            timeout: configuration.timeout,
            kerberos: configuration.kerberos
        ))
    }

    static func resolveKerberosCredentials(
        username: String?,
        password: String?,
        extraConfig: String?
    ) -> NFSKerberosCredentials? {
        let trimmedUser = (username ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var extraDict: [String: Any] = [:]
        if let raw = extraConfig?.trimmingCharacters(in: .whitespacesAndNewlines),
           raw.hasPrefix("{"),
           let data = raw.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            extraDict = obj
        }
        let secStr = ((extraDict["nfsSecurity"] as? String) ?? (extraDict["kerberosSecurity"] as? String) ?? "").lowercased()
        let realm = (extraDict["kerberosRealm"] as? String) ?? (extraDict["realm"] as? String)
        let kdcHost = extraDict["kdcHost"] as? String
        let kdcPort: UInt16? = {
            if let p = extraDict["kdcPort"] as? Int, (1...65_535).contains(p) { return UInt16(p) }
            if let s = extraDict["kdcPort"] as? String, let p = UInt16(s) { return p }
            return nil
        }()
        let svcHost = (extraDict["nfsServiceHost"] as? String) ?? (extraDict["serviceHost"] as? String)

        guard !trimmedUser.isEmpty || !secStr.isEmpty || !(realm ?? "").isEmpty else {
            return nil
        }
        let sec: NFSKerberosSecurity = switch secStr {
        case "krb5": .krb5
        case "krb5i": .krb5i
        case "krb5p": .krb5p
        default: .auto
        }
        return NFSKerberosCredentials(
            principal: trimmedUser,
            password: password ?? "",
            realm: realm,
            kdcHost: kdcHost,
            kdcPort: kdcPort,
            serviceHost: svcHost,
            security: sec
        )
    }

    static func kerberosCredentials(for source: MusicSource) -> NFSKerberosCredentials? {
        guard source.authType != .none else { return nil }
        let hasUser = !(source.username ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasExtra = !(source.extraConfig ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasUser || hasExtra else { return nil }
        #if os(tvOS)
        let cred = TVCredentialStore.credential(for: source, bundle: nil)
        return resolveKerberosCredentials(
            username: cred.username ?? source.username,
            password: cred.password,
            extraConfig: source.extraConfig
        )
        #else
        let pw: String? = if case .found(let secret) = KeychainService.passwordLookup(for: source.id) { secret } else { nil }
        return resolveKerberosCredentials(
            username: source.username,
            password: pw,
            extraConfig: source.extraConfig
        )
        #endif
    }

    deinit {
        let owned = client
        Task { await owned.unmount() }
    }

    func mount(exportPath: String) async throws {
        try await client.mount(exportPath: exportPath)
    }

    func unmount() async {
        await client.unmount()
    }

    static func exports(host: String, timeout: TimeInterval) async throws -> [String] {
        try await NFSClient.listExports(host: host, timeout: timeout)
    }

    func listDirectory(_ path: String) async throws -> [DirectoryEntry] {
        let entries = try await client.listDirectory(path)
        return entries.map { entry in
            DirectoryEntry(
                name: entry.name,
                type: entry.type.rawValue,
                mode: entry.mode,
                size: entry.size,
                mtimeSeconds: entry.mtimeSeconds,
                mtimeMicroseconds: entry.mtimeMicroseconds,
                mtimeNanoseconds: entry.mtimeNanoseconds,
                ctimeSeconds: entry.ctimeSeconds,
                ctimeNanoseconds: entry.ctimeNanoseconds
            )
        }
    }

    func fileSize(_ path: String) async throws -> UInt64 {
        try await client.fileSize(path)
    }

    func read(
        _ path: String,
        offset: UInt64,
        length: Int,
        shouldContinue: @escaping @Sendable () -> Bool = { true }
    ) async throws -> Data {
        try await client.read(path, offset: offset, length: length, shouldContinue: shouldContinue)
    }

    func download(_ path: String, to localURL: URL) async throws {
        try await client.download(path, to: localURL)
    }

    func upload(from localURL: URL, to path: String, createFlags: Int32?, mode: Int32 = 0o600) async throws {
        let exclusive = createFlags.map { ($0 & O_EXCL) != 0 } ?? false
        try await client.upload(
            from: localURL,
            to: path,
            exclusive: exclusive,
            mode: UInt32(bitPattern: mode) & 0o7777
        )
    }

    func remove(_ path: String) async throws {
        try await client.remove(path, isDirectory: false)
    }

    func rename(_ path: String, to newPath: String) async throws {
        try await client.rename(path, to: newPath)
    }

    func makeDirectory(_ path: String) async throws {
        try await client.makeDirectory(path)
    }
}
