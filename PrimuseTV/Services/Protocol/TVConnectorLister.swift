#if os(tvOS)
import CryptoKit
import Foundation
import PrimuseKit

/// 把 iOS / macOS 那套 `MusicSourceConnector` 直接搬到电视端当目录列举器用。
///
/// 电视端此前给每种协议单独写一份 lister,和手机端的实现容易走偏。凡是纯
/// Foundation 的连接器(SFTP / UPnP / 各家云盘)都没有必要重写:它们的
/// `listFiles(at:)` 返回的 `RemoteFileItem` 字段与 `TVDirEntry` 一一对应,
/// 包成一层就能复用,连 providerID、revision 这些扫描去重要用的字段都不会丢。
actor TVConnectorLister: TVDirectoryLister {
    private let connector: any MusicSourceConnector
    private let rootPath: String
    private let stableIdentity: Bool
    private let prepare: (@Sendable () async -> Void)?
    private var prepared = false
    private var connected = false
    private var readyTask: Task<Void, Error>?

    /// - Parameters:
    ///   - rootPath: 该连接器认的根。路径传空或 "/" 时用它替换。
    ///   - usesStableProviderSongIdentity: 云盘用 item ID 定位文件,重命名后
    ///     路径会变但 ID 不变,扫描器据此判断能否用 providerID 做歌曲身份。
    ///   - prepare: 首次列举前跑一次的准备动作(云盘用来把电视端的凭据补进
    ///     连接器要读的那份钥匙串)。`makeLister` 是同步的,所以只能推迟到这里。
    init(
        connector: any MusicSourceConnector,
        rootPath: String = "/",
        usesStableProviderSongIdentity: Bool = false,
        prepare: (@Sendable () async -> Void)? = nil
    ) {
        self.connector = connector
        self.rootPath = rootPath
        self.stableIdentity = usesStableProviderSongIdentity
        self.prepare = prepare
    }

    nonisolated var usesStableProviderSongIdentity: Bool { stableIdentity }
    nonisolated var directoryListingConcurrency: Int { connector.directoryListingConcurrency }

    // 只有扫描会启动缓存。浏览器、播放和强制重读一直使用实时列表。
    private var folderCache: TVCloudFolderCache?
    private var pCloudVersion: TVCloudFolderCache.Version?
    private var checkedAccount = false
    private var pCloudAccountTask: Task<TVCloudFolderCache.Version?, Error>?
    private var folders: [String: BaiduDirectoryRefresh.Metadata] = [:]

    func beginScan(sourceID: String, roots: [String], deep: Bool) {
        folders.removeAll()
        guard connector is BaiduPanSource || connector is PCloudSource else { return }
        checkedAccount = false
        pCloudVersion = nil
        pCloudAccountTask?.cancel()
        pCloudAccountTask = nil
        folderCache = TVCloudFolderCache(sourceID: sourceID, roots: roots, deep: deep)
    }

    private func ensureReady() async throws {
        if prepared && connected { return }
        if let existing = readyTask {
            try await existing.value
            return
        }
        let prepareClosure = prepare
        let connectorRef = connector
        let task = Task<Void, Error> {
            if let prepareClosure { await prepareClosure() }
            try await connectorRef.connect()
        }
        readyTask = task
        do {
            try await task.value
            prepared = true
            connected = true
            readyTask = nil
        } catch {
            readyTask = nil
            throw error
        }
    }

    private func resolvePCloudVersion(_ pcloud: PCloudSource) async throws -> TVCloudFolderCache.Version? {
        if checkedAccount { return pCloudVersion }
        if let existing = pCloudAccountTask {
            return try await existing.value
        }
        let task = Task<TVCloudFolderCache.Version?, Error> {
            do {
                let user = try await pcloud.accountIdentifier()
                let token = try await pcloud.currentAccountChangeToken()
                return .pcloud(Data(SHA256.hash(data: Data((user + "\0" + token).utf8))))
            } catch {
                try Task.checkCancellation()
                return nil
            }
        }
        pCloudAccountTask = task
        do {
            let version = try await task.value
            pCloudVersion = version
            checkedAccount = true
            pCloudAccountTask = nil
            return version
        } catch {
            pCloudAccountTask = nil
            throw error
        }
    }

    private func verifiedEntries(_ target: String, cache: TVCloudFolderCache,
                                 baidu: BaiduPanSource) async throws -> [TVDirEntry]? {
        guard let folder = folders[target],
              let entries = cache.read(target, version: .baidu(folder.id, folder.modified)) else { return nil }
        var expected = [Int64: String]()
        for entry in entries where entry.isDir {
            guard let key = entry.providerID, let id = BaiduSnapshotIdentity.fsID(from: key),
                  expected.updateValue(entry.path, forKey: id) == nil else { return nil }
        }
        do {
            guard let current = try await BaiduDirectoryRefresh.checkChildren(expected, lookup: { ids in
                try await baidu.directoryMetadata(ids)
            }) else { return nil }
            return entries.map { item in
                guard let child = current[item.path], item.isDir else { return item }
                return TVDirEntry(name: item.name, isDir: true, size: item.size, path: item.path,
                                  providerID: item.providerID, parentPath: item.parentPath,
                                  modifiedDate: child.modified, revision: item.revision)
            }
        } catch CloudDriveError.invalidResponse, CloudDriveError.fileNotFound, CloudDriveError.apiError {
            try Task.checkCancellation()
            return nil
        }
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        try await ensureReady()
        let target = (path.isEmpty || path == "/") ? rootPath : path
        if let folderCache, let pcloud = connector as? PCloudSource {
            guard let version = try await resolvePCloudVersion(pcloud) else {
                return try await liveEntries(target)
            }
            if let entries = folderCache.read(target, version: version) { return entries }
            let entries = try await liveEntries(target)
            folderCache.store(entries, path: target, version: version)
            return entries
        }
        let entries: [TVDirEntry]
        if let folderCache, let baidu = connector as? BaiduPanSource,
           let cached = try await verifiedEntries(target, cache: folderCache, baidu: baidu) {
            entries = cached
        } else {
            entries = try await liveEntries(target)
            if let folder = folders[target] {
                folderCache?.store(entries, path: target, version: .baidu(folder.id, folder.modified))
            }
        }
        if folderCache != nil {
            for child in entries where child.isDir {
                guard let key = child.providerID, let id = BaiduSnapshotIdentity.fsID(from: key), id > 0,
                      let modified = child.modifiedDate, modified.timeIntervalSince1970 > 0 else {
                    folders[child.path] = nil
                    continue
                }
                folders[child.path] = .init(id: id, path: child.path, modified: modified)
            }
        }
        return entries
    }

    private func liveEntries(_ target: String) async throws -> [TVDirEntry] {
        let items = try await CloudDriveHelper.receivingLongAnswers { try await connector.listFiles(at: target) }
        return items.map {
            TVDirEntry(
                name: $0.name,
                isDir: $0.isDirectory,
                size: $0.size,
                path: $0.path,
                providerID: $0.providerID,
                parentPath: $0.parentPath ?? target,
                modifiedDate: $0.modifiedDate,
                revision: $0.revision
            )
        }
    }
}

/// 固定槽位限制整份缓存的空间。碰撞、过期、缺字段或同秒写入时均重新列目录。
private struct TVCloudFolderCache {
    enum Version: Codable, Equatable {
        case baidu(Int64, Date)
        case pcloud(Data)
    }

    private struct Listing: Codable {
        let scope: String
        let version: Version
        let path: String
        let captured: Date
        let entries: [TVDirEntry]
    }

    private let scope: String
    private let deep: Bool
    private let started = Date()
    private static let byteLimit = 64 * 1024
    private static let base = URL.cachesDirectory.appendingPathComponent("CloudFolderListings-v1", isDirectory: true)

    init(sourceID: String, roots: [String], deep: Bool) {
        self.deep = deep
        scope = ([sourceID] + roots.sorted()).joined(separator: "\0")
        try? FileManager.default.createDirectory(at: Self.base, withIntermediateDirectories: true)
    }

    private func location(_ path: String) -> URL {
        let hash = Data(SHA256.hash(data: Data((scope + "\0" + path).utf8)))
        let slot = Int(hash[0]) * 16 + Int(hash[1] >> 4)
        return Self.base.appendingPathComponent(String(slot))
    }

    func read(_ path: String, version: Version) -> [TVDirEntry]? {
        guard !deep, let file = try? FileHandle(forReadingFrom: location(path)) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: Self.byteLimit + 1), data.count <= Self.byteLimit,
              let listing = try? PropertyListDecoder().decode(Listing.self, from: data),
              listing.scope == scope, listing.path == path, listing.version == version,
              (0..<86_400).contains(started.timeIntervalSince(listing.captured)),
              listing.entries.allSatisfy({ $0.parentPath == path }) else { return nil }
        if case .baidu(_, let modified) = version {
            guard listing.captured.timeIntervalSince(modified) > 2,
                  listing.entries.allSatisfy({ ($0.path as NSString).deletingLastPathComponent == path }) else { return nil }
        }
        return listing.entries
    }

    func store(_ entries: [TVDirEntry], path: String, version: Version) {
        guard entries.count <= 1024 else { return }
        let listing = Listing(scope: scope, version: version, path: path, captured: started, entries: entries)
        guard let data = try? PropertyListEncoder().encode(listing), data.count <= Self.byteLimit else { return }
        try? data.write(to: location(path), options: .atomic)
    }
}

/// 用连接器的 `fetchRange` 给 `TVProtocolResourceLoader` 供字节。
///
/// AVPlayer 在第一次 range 请求前就要知道 contentLength,而 `MusicSourceConnector`
/// 没有单文件 stat 方法。优先用扫描时记下的文件大小,只有它缺失(老库、刚从手机
/// 同步过来还没补全)时才退回列一次父目录 —— 大目录每次起播都 LIST 一遍太贵。
actor TVConnectorByteReader: ByteRangeReader {
    private let connector: any MusicSourceConnector
    private let filePath: String
    private let prepare: (@Sendable () async -> Void)?
    private var prepared = false
    private var cachedLength: Int64?
    private var connected = false
    private let gate = TVProtocolOperationGate()

    init(
        connector: any MusicSourceConnector,
        filePath: String,
        knownLength: Int64? = nil,
        prepare: (@Sendable () async -> Void)? = nil
    ) {
        self.connector = connector
        self.filePath = filePath
        self.prepare = prepare
        if let knownLength, knownLength > 0 { self.cachedLength = knownLength }
    }

    private func ensureConnected() async throws {
        if !prepared {
            await prepare?()
            prepared = true
        }
        guard !connected else { return }
        try await connector.connect()
        connected = true
    }

    func contentLength() async throws -> Int64 {
        if let cachedLength { return cachedLength }
        return try await withSerializedOperation {
            if let cachedLength = self.cachedLength { return cachedLength }
            try await self.ensureConnected()
            let parent = TVConnectorPathPolicy.parentDirectory(of: self.filePath)
            let name = TVConnectorPathPolicy.lastComponent(of: self.filePath)
            let items = try await self.connector.listFiles(at: parent)
            guard let match = items.first(where: {
                $0.path == self.filePath || ($0.name == name && !$0.isDirectory)
            }) else {
                throw TVScanError.connectFailed
            }
            self.cachedLength = match.size
            return match.size
        }
    }

    func read(offset: Int64, length: Int64) async throws -> Data {
        try await withSerializedOperation {
            try await self.ensureConnected()
            return try await self.connector.fetchRange(
                path: self.filePath, offset: offset, length: length
            )
        }
    }

    func close() async {
        await gate.acquire()
        await connector.disconnect()
        connected = false
        await gate.release()
    }

    /// 连接器内部包着一个可变会话(SFTP 是一条 SSH 通道),读操作必须整体串行,
    /// 只把属性放进 actor 不够 —— `await` 期间 actor 会重入。
    private func withSerializedOperation<T: Sendable>(
        _ operation: () async throws -> T
    ) async throws -> T {
        await gate.acquire()
        do {
            try Task.checkCancellation()
            let result = try await operation()
            try Task.checkCancellation()
            await gate.release()
            return result
        } catch {
            await gate.release()
            throw error
        }
    }
}

/// 远端路径的父目录 / 末段拆分。远端一律是 POSIX 分隔符,不能用 `URL` 去算
/// (`URL` 会把 `#`、`?` 当成片段分隔符,云盘的文件名里这两个字符都是合法的)。
enum TVConnectorPathPolicy {
    static func parentDirectory(of path: String) -> String {
        guard let index = path.lastIndex(of: "/") else { return "/" }
        let parent = String(path[path.startIndex..<index])
        return parent.isEmpty ? "/" : parent
    }

    static func lastComponent(of path: String) -> String {
        guard let index = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: index)...])
    }
}
#endif
