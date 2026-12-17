import Foundation
import NFSKit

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
        var version: Version
        var timeout: TimeInterval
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
            port: configuration.version == .v4 ? configuration.port : nil,
            version: configuration.version == .v4 ? .v4 : .v3,
            timeout: configuration.timeout
        ))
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
