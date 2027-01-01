import Foundation
import NFSKit
import PrimuseKit
import SMBKit

struct NFSRemoteEntry: Sendable {
    let name: String
    let path: String
    let isDirectory: Bool
    let size: Int64
    let modifiedDate: Date?
}

protocol NFSClientBackend: AnyObject, Sendable {
    func connect(exportPath: String) async throws
    func disconnect() async
    func listExports() async throws -> [String]
    func listDirectory(path: String) async throws -> [NFSRemoteEntry]
    func fileSize(path: String) async throws -> Int64
    func read(path: String, offset: Int64, length: Int64) async throws -> Data
    func remove(path: String) async throws
    func download(path: String, to localURL: URL) async throws
    func upload(localURL: URL, to path: String) async throws
    func rename(path: String, to newPath: String) async throws
}

/// NFSv3,也是 Auto 的第一选择。挂载方式、导出列表和目录项的路径、修改时间
/// 都与之前的 NFSKit 客户端一致:修改时间进了歌曲的文件版本,算法一变,已扫描
/// 的歌就会被当成换了文件。
final class NFSv3ClientBackend: NFSClientBackend {
    private let host: String
    private let session: LibNFSSession

    init(host: String, sourceID: String, kerberos: NFSKerberosCredentials? = nil) {
        let host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        self.host = host
        self.session = LibNFSSession(
            configuration: .init(
                host: host,
                port: nil,
                version: .v3,
                timeout: RemoteRequestDeadline.standardStallTimeout,
                kerberos: kerberos
            ),
            label: "v3.\(sourceID)"
        )
    }

    func connect(exportPath: String) async throws {
        try await session.mount(exportPath: exportPath)
    }

    func disconnect() async {
        await session.unmount()
    }

    func listExports() async throws -> [String] {
        try await LibNFSSession.exports(host: host, timeout: RemoteRequestDeadline.standardStallTimeout)
    }

    func listDirectory(path: String) async throws -> [NFSRemoteEntry] {
        try await session.listDirectory(path).map { entry in
            NFSRemoteEntry(
                name: entry.name,
                path: (path as NSString).appendingPathComponent(entry.name),
                isDirectory: entry.isNFS3Directory,
                size: Int64(clamping: entry.size),
                modifiedDate: NFSv3EntryDatePolicy.modifiedDate(
                    seconds: entry.mtimeSeconds,
                    nanoseconds: entry.mtimeNanoseconds
                )
            )
        }
    }

    func fileSize(path: String) async throws -> Int64 {
        Int64(clamping: try await session.fileSize(path))
    }

    func read(path: String, offset: Int64, length: Int64) async throws -> Data {
        guard let end = SafeByteRange.exclusiveEnd(offset: offset, length: length) else {
            return Data()
        }
        return try await session.read(
            path,
            offset: UInt64(offset),
            length: Int(clamping: end - offset)
        )
    }

    func remove(path: String) async throws {
        try await session.remove(path)
    }

    func download(path: String, to localURL: URL) async throws {
        try await session.download(path, to: localURL)
    }

    func upload(localURL: URL, to path: String) async throws {
        try await session.upload(from: localURL, to: path, createFlags: O_RDWR | O_CREAT | O_EXCL)
    }

    func rename(path: String, to newPath: String) async throws {
        try await session.rename(path, to: newPath)
    }
}

/// NFSv4。没有 MOUNT 协议,伪文件系统的根总能浏览;配置了端口时直接连那个端口。
final class NFSv4ClientBackend: NFSClientBackend {
    private let session: LibNFSSession

    init(host: String, port: Int?, sourceID: String, kerberos: NFSKerberosCredentials? = nil) {
        self.session = LibNFSSession(
            configuration: .init(
                host: host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
                port: port,
                version: .v4,
                timeout: 30,
                kerberos: kerberos
            ),
            label: "v4.\(sourceID)"
        )
    }

    func connect(exportPath: String) async throws {
        try await session.mount(exportPath: exportPath)
    }

    func disconnect() async {
        await session.unmount()
    }

    func listExports() async throws -> [String] {
        // NFSv4 has no separate MOUNT export-discovery protocol. Its pseudo
        // filesystem root is always browsable; a configured export path is
        // mounted directly by NFSSource instead.
        ["/"]
    }

    func listDirectory(path: String) async throws -> [NFSRemoteEntry] {
        let normalizedParent = NFSSelectionPathCodec.normalizedRelativePath(path)
        return try await session.listDirectory(path).map { entry in
            let seconds = TimeInterval(entry.mtimeSeconds)
            let microseconds = TimeInterval(entry.mtimeMicroseconds) / 1_000_000
            return NFSRemoteEntry(
                name: entry.name,
                path: normalizedParent == "/" ? "/\(entry.name)" : "\(normalizedParent)/\(entry.name)",
                isDirectory: entry.isModeDirectory || entry.isNFS3Directory,
                size: Int64(clamping: entry.size),
                modifiedDate: seconds > 0 ? Date(timeIntervalSince1970: seconds + microseconds) : nil
            )
        }
    }

    func fileSize(path: String) async throws -> Int64 {
        Int64(clamping: try await session.fileSize(path))
    }

    func read(path: String, offset: Int64, length: Int64) async throws -> Data {
        guard offset >= 0, length > 0 else { return Data() }
        return try await session.read(path, offset: UInt64(offset), length: Int(clamping: length))
    }

    func remove(path: String) async throws {
        try await session.remove(path)
    }

    func download(path: String, to localURL: URL) async throws {
        try await session.download(path, to: localURL)
    }

    func upload(localURL: URL, to path: String) async throws {
        try await session.upload(from: localURL, to: path, createFlags: nil)
    }

    func rename(path: String, to newPath: String) async throws {
        try await session.rename(path, to: newPath)
    }
}

enum NFSDeletionFailure {
    /// 挂载导出目录、找上级文件夹、删文件都可能答「没有」。只有对删文件那一步答的才说明文件没了；
    /// 前两步答的多半是盘没挂上，不能当成这首歌已经删了。连接出的错也可能带着同一个系统错误码，说的不是文件。
    static func resolved(_ error: any Error, deleting path: String) -> any Error {
        switch error as? NFSError {
        case .nfs3Status(2, operation: "remove"), .nfs4Status(2, operation: "remove"): SourceError.fileNotFound(path)
        case .nfs3Status(2, _), .nfs4Status(2, _), .mountStatus(2, _): SourceError.pathNotFound(path)
        default: SourceManager.isMissingFileError(error) ? SourceError.connectionFailed(error.localizedDescription) : error
        }
    }
}

extension NFSClientBackend {
    /// 删歌本身的文件。NFS 服务器按字节比文件名，答「没有」时文件可能还在，只是重音字母换了一种拼写（é 是一个字符还是两个）；
    /// 认成没了，再扫描也不会加回来。用另一种拼写只看一眼，不删：在就留着这首歌，看不清楚也留着。
    func removeSong(path: String) async throws {
        do { try await remove(path: path) } catch let gone as NFSError {
            guard case SourceError.fileNotFound = NFSDeletionFailure.resolved(gone, deleting: path),
                  let other = SMBClient.alternateFileName(in: path) else { throw gone }
            do { _ = try await fileSize(path: other) } catch NFSError.nfs3Status(2, operation: "lookup"), NFSError.nfs4Status(2, operation: "lookup") { throw gone }
            throw SourceError.pathNotFound(path)
        }
    }
}
