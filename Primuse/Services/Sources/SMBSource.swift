import Foundation
import AMSMB2
import PrimuseKit

/// AMSMB2 wraps one mutable libsmb2 context. Swift actor isolation alone is
/// not sufficient here because every AMSMB2 call suspends: while one call is
/// awaiting I/O, another actor entry can disconnect or replace that same C
/// context. Keep the complete request/retry lifecycle mutually exclusive.
private actor SMBOperationGate {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if waiters.isEmpty {
            isLocked = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

actor SMBSource: MusicSourceConnector, EmbeddedMetadataWritebackAdapter, PathFileRenameConnector {
    let sourceID: String
    nonisolated let supportsSidecarWriting = true
    private let host: String
    private let port: Int
    private let sharePath: String
    private let username: String
    private let password: String
    private var client: SMB2Manager?
    private var connectedShareName: String?
    private let operationGate = SMBOperationGate()
    /// Playback prefetch uses a separate libsmb2 context/TCP session. AMSMB2
    /// serializes each context, so sharing the foreground context made a slow
    /// 1 MB prefetch block decoder reads long enough to underrun.
    private var backgroundClient: SMB2Manager?
    private var backgroundConnectedShareName: String?
    private let backgroundOperationGate = SMBOperationGate()
    /// 标签读取专用的 libsmb2 会话, 每条各自 TCP、登录、树连接和一把闸门。原来标签
    /// 读取挤在后台那一条上, 补读开几个读取位都只在它前面排队, 还拖住播放预取。
    /// 请求被放弃的会话照旧退役不关; 退役多了或服务器不肯多开会话, 本次连接期间
    /// 改回后台那一条。
    /// 只在 actor 里读写; `deinit` 时已没有别的引用, 只在那里给会话设一下超时。
    private final class MetadataLane: @unchecked Sendable {
        let index: Int
        let gate = SMBOperationGate()
        var client: SMB2Manager?
        var shareName: String?
        var hasSucceeded = false
        init(index: Int) { self.index = index }
    }
    private var metadataLanes: [MetadataLane] = []
    private var metadataLaneCursor = 0
    private var metadataLanesDisabled = false
    private var metadataRetirements = 0
    private var lastMetadataReadAt: Date?
    private var metadataIdleTask: Task<Void, Never>?
    private static let metadataLaneLimit = 3
    private static let metadataRetirementLimit = 2
    private static let metadataIdleTimeout: TimeInterval = 60
    private let cacheDirectory: URL
    /// 答过「空回执 → 新会话上读不了」的（操作，位置），见 `SMBLocationFailurePolicy`；日志里已经记过完整特征的位置。
    private var failureLedger = SMBLocationCooldownLedger()
    private var loggedLocationKeys: Set<String> = []
    /// 每条车道上一次做成的操作：空回执多半出在某种操作之后的下一个请求上，日志里带上它好对照。
    private var lastCompletedOperation: [String: String] = [:]

    private enum ResolvedPath {
        case serverRoot
        case share(name: String, relativePath: String)
    }

    init(sourceID: String, host: String, port: Int = 445, sharePath: String, username: String, password: String) {
        self.sourceID = sourceID
        self.host = host
        self.port = port
        self.sharePath = Self.normalizeShareName(sharePath)
        self.username = username
        self.password = password

        // Per-source cache dir avoids file-name collisions when two SMB sources
        // happen to expose files with the same path.
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("primuse_smb_cache")
            .appendingPathComponent(sourceID)
            .appendingPathComponent(MusicSourceSecurityRevision.cacheNamespace(for: sourceID))
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        self.cacheDirectory = cacheDir
    }

    deinit {
        // Releasing a still connected session makes AMSMB2 log off
        // synchronously on whichever thread lets go of it. Nothing is in
        // flight on the sessions held here (busy ones are retired), so give
        // that goodbye AMSMB2's old bounded wait instead of `libraryTimeout`.
        client?.timeout = RemoteRequestDeadline.standardStallTimeout
        backgroundClient?.timeout = RemoteRequestDeadline.standardStallTimeout
        for lane in metadataLanes {
            lane.client?.timeout = RemoteRequestDeadline.standardStallTimeout
        }
    }

    func connect() async throws {
        try await runWithRetry("connect", at: sharePath.isEmpty ? nil : "/" + sharePath) {
            if self.sharePath.isEmpty == false {
                _ = try await self.ensureConnectedShare(named: self.sharePath)
            } else {
                _ = try await self.rawListShares()
            }
        }
    }

    func disconnect() async {
        await operationGate.acquire()
        await backgroundOperationGate.acquire()
        let lanes = metadataLanes
        for lane in lanes { await lane.gate.acquire() }
        if let client, connectedShareName != nil {
            await Self.closeShare(on: client, lane: "foreground")
        }
        if let backgroundClient, backgroundConnectedShareName != nil {
            await Self.closeShare(on: backgroundClient, lane: "background")
        }
        for lane in lanes {
            if let laneClient = lane.client, lane.shareName != nil {
                await Self.closeShare(on: laneClient, lane: "metadata\(lane.index)")
            }
            lane.client = nil
            lane.shareName = nil
        }
        connectedShareName = nil
        client = nil
        backgroundConnectedShareName = nil
        backgroundClient = nil
        metadataLanesDisabled = false
        metadataRetirements = 0
        metadataIdleTask?.cancel()
        metadataIdleTask = nil
        for lane in lanes.reversed() { await lane.gate.release() }
        await backgroundOperationGate.release()
        await operationGate.release()
    }

    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        let normalizedPath = Self.normalizeRemotePath(path)

        switch try resolve(path: normalizedPath) {
        case .serverRoot:
            let shares = try await runWithRetry("shares") { try await self.rawListShares() }
            return shares
                .filter { Self.isUserVisibleShare($0.name) }
                .map { share in
                    RemoteFileItem(
                        name: share.name,
                        path: Self.appendPathComponent(share.name, to: normalizedPath),
                        isDirectory: true,
                        size: 0,
                        modifiedDate: nil
                    )
                }
                .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }

        case .share(let shareName, let relativePath):
            let depth = relativePath.split(separator: "/").count
            do {
                let entries = try await runWithRetry("list", at: normalizedPath) {
                    let client = try await self.ensureConnectedShare(named: shareName)
                    return try await Self.awaitRequest(stallTimeout: RemoteRequestDeadline.listingStallTimeout) { _ in
                        let items = try await client.contentsOfDirectory(atPath: relativePath)
                        return items
                            .filter { Self.isUserVisibleEntry(($0[.nameKey] as? String) ?? "") }
                            .map { item -> RemoteFileItem in
                                let name = item[.nameKey] as? String ?? ""
                                let isDir = (item[.fileResourceTypeKey] as? URLFileResourceType) == .directory
                                let size = item[.fileSizeKey] as? Int64 ?? 0
                                let modified = item[.contentModificationDateKey] as? Date
                                return RemoteFileItem(
                                    name: name,
                                    path: Self.appendPathComponent(name, to: normalizedPath),
                                    isDirectory: isDir,
                                    size: size,
                                    modifiedDate: modified,
                                    revision: Self.fileRevision(size: size, modifiedDate: modified)
                                )
                            }
                            .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
                    }
                }
                if relativePath == "/" {
                    plog("✅ SMB foreground listFiles root succeeded host=\(host):\(port) count=\(entries.count)")
                }
                return entries
            } catch {
                if !OperationCancellationPolicy.isCancellation(error) {
                    plog("⚠️ SMB foreground listFiles failed host=\(host):\(port) depth=\(depth) error=\(SMBURLPolicy.errorSummary(error))")
                }
                throw error
            }
        }
    }

    func localURL(for path: String) async throws -> URL {
        let normalizedPath = Self.normalizeRemotePath(path)
        let resolvedPath = try resolve(path: normalizedPath)

        guard case let .share(shareName, relativePath) = resolvedPath else {
            throw SourceError.connectionFailed("SMB share not selected")
        }

        let localURL = cacheDirectory.appendingPathComponent(
            Self.cacheFileName(for: normalizedPath)
        )

        if FileManager.default.fileExists(atPath: localURL.path) {
            return localURL
        }

        // Download to a sibling temp path then atomically rename. If the download
        // is cancelled or the connection drops mid-stream we don't want a half-written
        // file lingering at `localURL` that future calls will think is complete.
        let tempURL = cacheDirectory.appendingPathComponent(
            "\(Self.cacheFileName(for: normalizedPath)).part-\(UUID().uuidString)"
        )

        do {
            try await runWithRetry("download", at: normalizedPath) {
                let client = try await self.ensureConnectedShare(named: shareName)
                try await Self.awaitRequest { activity in
                    try await client.downloadItem(atPath: relativePath, to: tempURL) { _, _ in
                        activity.noteProgress()
                    }
                }
            }
            if FileManager.default.fileExists(atPath: localURL.path) {
                try? FileManager.default.removeItem(at: tempURL)
            } else {
                try FileManager.default.moveItem(at: tempURL, to: localURL)
            }
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
        return localURL
    }

    /// SMB2 READ command via AMSMB2's `contents(atPath:range:)`。底层是 libsmb2
     /// 的 SMB2 READ (8-byte offset), 协议级支持 byte range, 让 CloudPlaybackSource
     /// 边下边播替代整文件下载。
    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        try await fetchRange(
            path: path,
            offset: offset,
            length: length,
            priority: .userInitiated
        )
    }

    func fetchRange(
        path: String,
        offset: Int64,
        length: Int64,
        priority: RangeFetchPriority
    ) async throws -> Data {
        guard length > 0 else { return Data() }
        let normalizedPath = Self.normalizeRemotePath(path)
        let resolvedPath = try resolve(path: normalizedPath)
        guard case let .share(shareName, relativePath) = resolvedPath else {
            throw SourceError.connectionFailed("SMB share not selected")
        }

        switch priority {
        case .userInitiated:
            return try await runWithRetry("read", at: normalizedPath) {
                let client = try await self.ensureConnectedShare(named: shareName)
                return try await self.readRange(
                    client: client,
                    relativePath: relativePath,
                    offset: offset,
                    length: length
                )
            }
        case .background:
            return try await runBackgroundWithRetry("read", at: normalizedPath) {
                let client = try await self.ensureBackgroundConnectedShare(
                    named: shareName
                )
                return try await self.readRange(
                    client: client,
                    relativePath: relativePath,
                    offset: offset,
                    length: length
                )
            }
        }
    }

    func fetchMetadataRange(
        path: String,
        offset: Int64,
        length: Int64,
        intent: MetadataRangeReadIntent
    ) async throws -> Data {
        guard length > 0 else { return Data() }
        let normalizedPath = Self.normalizeRemotePath(path)
        guard case let .share(shareName, relativePath) = try resolve(path: normalizedPath) else {
            throw SourceError.connectionFailed("SMB share not selected")
        }
        guard !metadataLanesDisabled else {
            return try await fetchRange(path: path, offset: offset, length: length, priority: .background)
        }
        let lane = nextMetadataLane()
        lastMetadataReadAt = Date()
        scheduleMetadataIdleClose()
        do {
            let data = try await runMetadataWithRetry(on: lane, at: normalizedPath) {
                let client = try await self.ensureMetadataConnectedShare(lane, named: shareName)
                return try await self.readRange(
                    client: client,
                    relativePath: relativePath,
                    offset: offset,
                    length: length
                )
            }
            lane.hasSucceeded = true
            return data
        } catch {
            if OperationCancellationPolicy.isCancellation(error) { throw error }
            if let sourceError = error as? SourceError {
                switch sourceError {
                case .fileNotFound, .pathNotFound: throw error
                default: break
                }
            }
            // 这条会话从没读成过: 多半是服务器不肯给同一账号再开会话。本次连接
            // 期间改回后台那一条, 这一段也用它再读一遍。
            guard !lane.hasSucceeded else { throw error }
            metadataLanesDisabled = true
            plog("⚠️ SMB metadata lanes disabled after \((error as NSError).domain)(\((error as NSError).code))")
            return try await fetchRange(path: path, offset: offset, length: length, priority: .background)
        }
    }

    private func nextMetadataLane() -> MetadataLane {
        if metadataLanes.count < Self.metadataLaneLimit {
            let lane = MetadataLane(index: metadataLanes.count)
            metadataLanes.append(lane)
            return lane
        }
        let lane = metadataLanes[metadataLaneCursor % metadataLanes.count]
        metadataLaneCursor &+= 1
        return lane
    }

    private func ensureMetadataConnectedShare(
        _ lane: MetadataLane,
        named shareName: String
    ) async throws -> SMB2Manager {
        let normalizedShareName = Self.normalizeShareName(shareName)
        guard normalizedShareName.isEmpty == false else {
            throw SourceError.connectionFailed("SMB share not selected")
        }
        try Task.checkCancellation()
        let client: SMB2Manager
        if let existing = lane.client {
            client = existing
        } else {
            client = try makeClient(lane: "metadata\(lane.index)")
            lane.client = client
        }
        if lane.shareName == normalizedShareName {
            return client
        }
        if lane.shareName != nil {
            lane.shareName = nil
            do {
                try await Self.awaitRequest { _ in try await client.disconnectShare() }
            } catch {
                if Self.isAbandonedRequest(error) {
                    retireMetadataClientIfRequestAbandoned(lane, error)
                    throw error
                }
            }
        }
        do {
            try await Self.awaitRequest { _ in
                try await client.connectShare(name: normalizedShareName)
            }
            try Task.checkCancellation()
        } catch {
            retireMetadataClientIfRequestAbandoned(lane, error)
            await invalidateMetadataConnection(lane)
            throw error
        }
        lane.shareName = normalizedShareName
        return client
    }

    private func invalidateMetadataConnection(_ lane: MetadataLane) async {
        if let laneClient = lane.client, lane.shareName != nil {
            await Self.closeShare(on: laneClient, lane: "metadata\(lane.index)")
        }
        lane.shareName = nil
        lane.client = nil
    }

    private func retireMetadataClientIfRequestAbandoned(_ lane: MetadataLane, _ error: Error) {
        guard let laneClient = lane.client, Self.isAbandonedRequest(error) else { return }
        Self.retire(laneClient, lane: "metadata\(lane.index)")
        lane.client = nil
        lane.shareName = nil
        metadataRetirements += 1
        if metadataRetirements >= Self.metadataRetirementLimit {
            // 退役的会话只能一直留着; 不让标签读取再多攒。
            metadataLanesDisabled = true
        }
    }

    private func runMetadataWithRetry<T: Sendable>(
        on lane: MetadataLane,
        at location: String,
        _ block: () async throws -> T
    ) async throws -> T {
        await lane.gate.acquire()
        do {
            let result = try await retrying(.metadata(lane), "read", location, block)
            await lane.gate.release()
            return result
        } catch {
            await lane.gate.release()
            throw error
        }
    }

    private func scheduleMetadataIdleClose() {
        guard metadataIdleTask == nil else { return }
        metadataIdleTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.metadataIdleTimeout))
                // 连接器已经释放就收工, 不空转。
                guard let self else { return }
                if await self.closeIdleMetadataLanes() { return }
            }
        }
    }

    /// 一分钟没有标签读取就断开专用会话(会话对象留着, 下次用时重连), 不长期多占 NAS 的连接。
    private func closeIdleMetadataLanes() async -> Bool {
        guard let lastMetadataReadAt,
              Date().timeIntervalSince(lastMetadataReadAt) >= Self.metadataIdleTimeout - 1 else {
            return false
        }
        metadataIdleTask = nil
        for lane in metadataLanes {
            await lane.gate.acquire()
            if let stillIdleSince = self.lastMetadataReadAt,
               Date().timeIntervalSince(stillIdleSince) >= Self.metadataIdleTimeout - 1 {
                await invalidateMetadataConnection(lane)
            }
            await lane.gate.release()
        }
        return true
    }

    private func readRange(
        client: SMB2Manager,
        relativePath: String,
        offset: Int64,
        length: Int64
    ) async throws -> Data {
        // offset < 0 表示从文件末尾倒数 (suffix range), AMSMB2 的
        // RangeExpression 接受 UInt64 所以负 offset 需要先拿 fileSize 转换。
        if offset < 0 {
            let attrs = try await Self.awaitRequest { _ in
                try await client.attributesOfItem(atPath: relativePath)
            }
            guard let total = (attrs[.fileSizeKey] as? Int64)
                    ?? (attrs[.fileSizeKey] as? Int).map({ Int64($0) }) else {
                throw SourceError.fileNotFound(relativePath)
            }
            let start = max(0, total + offset)
            guard let requestedEnd = SafeByteRange.exclusiveEnd(
                offset: start,
                length: length
            ) else {
                return Data()
            }
            let end = min(total, requestedEnd)
            guard start < end else { return Data() }
            return try await Self.readContents(
                client: client,
                relativePath: relativePath,
                range: UInt64(start)..<UInt64(end)
            )
        }
        guard let end = SafeByteRange.exclusiveEnd(
            offset: offset,
            length: length
        ) else {
            return Data()
        }
        return try await Self.readContents(
            client: client,
            relativePath: relativePath,
            range: UInt64(offset)..<UInt64(end)
        )
    }

    /// The read closes its file handle inside the same AMSMB2 call, which is
    /// where a reply to an abandoned read used to land (see
    /// `RemoteRequestDeadline`). Every completed chunk counts as progress.
    private static func readContents(
        client: SMB2Manager,
        relativePath: String,
        range: Range<UInt64>
    ) async throws -> Data {
        try await awaitRequest { activity in
            try await client.contents(
                atPath: relativePath,
                range: range,
                progress: { _, _ in activity.noteProgress() }
            )
        }
    }

    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        let localURL = try await localURL(for: path)
        return AsyncThrowingStream { continuation in
            Task {
                do {
                    let handle = try FileHandle(forReadingFrom: localURL)
                    defer { try? handle.close() }
                    let chunkSize = 64 * 1024
                    while true {
                        let data = try handle.read(upToCount: chunkSize) ?? Data()
                        if data.isEmpty { break }
                        continuation.yield(data)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        return AsyncThrowingStream { continuation in
            let producer = Task {
                do {
                    try await scanDirectory(path: path, continuation: continuation)
                    continuation.finish()
                } catch {
                    Task.isCancelled ? continuation.finish() : continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in producer.cancel() }
        }
    }

    func writeFile(data: Data, to path: String) async throws {
        try await writeFile(data: data, to: path, priority: .userInitiated)
    }

    func writeFile(
        data: Data,
        to path: String,
        priority: RangeFetchPriority
    ) async throws {
        let normalizedPath = Self.normalizeRemotePath(path)
        let resolvedPath = try resolve(path: normalizedPath)

        guard case let .share(shareName, relativePath) = resolvedPath else {
            throw SourceError.connectionFailed("SMB share not selected")
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("smb_upload_\(UUID().uuidString)")
        try data.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        switch priority {
        case .userInitiated:
            try await runWithRetry("write", at: normalizedPath) {
                let client = try await self.ensureConnectedShare(named: shareName)
                try await self.uploadOrOverwrite(
                    client: client,
                    localURL: tempURL,
                    data: data,
                    relativePath: relativePath
                )
            }
        case .background:
            try await runBackgroundWithRetry("write", at: normalizedPath) {
                let client = try await self.ensureBackgroundConnectedShare(named: shareName)
                try await self.uploadOrOverwrite(
                    client: client,
                    localURL: tempURL,
                    data: data,
                    relativePath: relativePath
                )
            }
        }
    }

    func moveFileWithoutReplacing(from: String, to: String, expected: EmbeddedMetadataRemoteFileState) async throws {
        guard (from as NSString).deletingLastPathComponent == (to as NSString).deletingLastPathComponent,
              case let .share(share, sourcePath) = try resolve(path: Self.normalizeRemotePath(from)),
              case let .share(destinationShare, destinationPath) = try resolve(path: Self.normalizeRemotePath(to)),
              share == destinationShare else { throw SongFileRenameError.unsupported }
        try await withSerializedOperation {
            let client = try await self.ensureConnectedShare(named: share)
            let attributes = try await Self.awaitRequest { _ in
                try await client.attributesOfItem(atPath: sourcePath)
            }
            let size = (attributes[.fileSizeKey] as? Int64) ?? (attributes[.fileSizeKey] as? Int).map(Int64.init) ?? 0
            let modified = attributes[.contentModificationDateKey] as? Date
            let current = EmbeddedMetadataRemoteFileState(fileSize: size, modifiedDate: modified,
                revision: Self.fileRevision(size: size, modifiedDate: modified))
            guard expected.matches(current) else { throw EmbeddedMetadataWritebackSourceError.conflict }
            try await Self.awaitRequest { _ in
                try await client.moveItem(atPath: sourcePath, toPath: destinationPath)
            }
        }
    }

    func canMutateDirectories() async -> Bool { true }

    func renameDirectory(at path: String, to newPath: String) async throws {
        guard (path as NSString).deletingLastPathComponent == (newPath as NSString).deletingLastPathComponent,
              case let .share(share, sourcePath) = try resolve(path: Self.normalizeRemotePath(path)),
              case let .share(destinationShare, destinationPath) = try resolve(path: Self.normalizeRemotePath(newPath)),
              share == destinationShare, sourcePath != "/", destinationPath != "/" else {
            throw SourceFolderMutationError.unsupported
        }
        try await withSerializedOperation {
            let client = try await self.ensureConnectedShare(named: share)
            // SMB 改名遇到同名会失败,但先看一眼能给出「已经有同名的」这句准话。
            if (try? await Self.awaitRequest({ _ in
                try await client.attributesOfItem(atPath: destinationPath)
            })) != nil {
                throw SourceFolderMutationError.destinationExists
            }
            try await Self.awaitRequest { _ in
                try await client.moveItem(atPath: sourcePath, toPath: destinationPath)
            }
        }
    }

    func moveItem(at path: String, to newPath: String, isDirectory: Bool) async throws {
        guard case let .share(share, sourcePath) = try resolve(path: Self.normalizeRemotePath(path)),
              case let .share(destinationShare, destinationPath) = try resolve(path: Self.normalizeRemotePath(newPath)),
              share == destinationShare, sourcePath != "/", destinationPath != "/" else {
            throw SourceFolderMutationError.unsupported
        }
        try await withSerializedOperation {
            let client = try await self.ensureConnectedShare(named: share)
            if (try? await Self.awaitRequest({ _ in
                try await client.attributesOfItem(atPath: destinationPath)
            })) != nil {
                throw SourceFolderMutationError.destinationExists
            }
            try await Self.awaitRequest { _ in
                try await client.moveItem(atPath: sourcePath, toPath: destinationPath)
            }
        }
    }

    func copyFileWithoutReplacing(at path: String, to newPath: String) async throws {
        guard case let .share(share, from) = try resolve(path: Self.normalizeRemotePath(path)),
              case let .share(toShare, to) = try resolve(path: Self.normalizeRemotePath(newPath)),
              share == toShare, from != "/", to != "/" else { throw SourceFolderMutationError.unsupported }
        let staging = ((to as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent(".primuse-copy-" + UUID().uuidString)
        try await withSerializedOperation {
            let client = try await self.ensureConnectedShare(named: share)
            do {
                try await Self.awaitRequest { activity in
                    try await client.copyItem(atPath: from, toPath: staging, recursive: false) { _, _ in
                        activity.noteProgress()
                        return true
                    }
                }
                try await Self.awaitRequest { _ in try await client.moveItem(atPath: staging, toPath: to) }
            } catch {
                self.retireClientIfRequestAbandoned(error)
                if self.client === client {
                    try? await Self.awaitRequest { _ in try await client.removeFile(atPath: staging) }
                }
                throw error
            }
        }
    }

    func deleteDirectory(at path: String) async throws {
        guard case let .share(_, relativePath) = try resolve(path: Self.normalizeRemotePath(path)),
              relativePath != "/" else {
            throw SourceFolderMutationError.unsupported
        }
        // AMSMB2 的 removeItem 遇到目录会连里面一起删。
        try await deleteFile(at: path)
    }

    func metadataWritebackState(for path: String) async throws -> EmbeddedMetadataRemoteFileState {
        let normalizedPath = Self.normalizeRemotePath(path)
        guard case let .share(shareName, relativePath) = try resolve(path: normalizedPath) else {
            throw SourceError.connectionFailed("SMB share not selected")
        }
        return try await runWithRetry("attributes", at: normalizedPath) {
            let client = try await self.ensureConnectedShare(named: shareName)
            let attributes = try await Self.awaitRequest { _ in
                try await client.attributesOfItem(atPath: relativePath)
            }
            let size = (attributes[.fileSizeKey] as? Int64)
                ?? (attributes[.fileSizeKey] as? Int).map(Int64.init)
                ?? 0
            let modifiedDate = attributes[.contentModificationDateKey] as? Date
            return EmbeddedMetadataRemoteFileState(
                fileSize: size,
                modifiedDate: modifiedDate,
                revision: Self.fileRevision(size: size, modifiedDate: modifiedDate)
            )
        }
    }

    func replaceMetadataFile(
        at path: String,
        with localURL: URL,
        expected: EmbeddedMetadataRemoteFileState
    ) async throws {
        let normalizedPath = Self.normalizeRemotePath(path)
        guard case let .share(shareName, relativePath) = try resolve(path: normalizedPath) else {
            throw SourceError.connectionFailed("SMB share not selected")
        }
        try await withSerializedOperation {
            let client = try await self.ensureConnectedShare(named: shareName)
            let directory = (relativePath as NSString).deletingLastPathComponent
            let fileName = (relativePath as NSString).lastPathComponent
            let nonce = UUID().uuidString
            let stagingName = ".\(fileName).primuse-writeback-\(nonce)"
            let backupName = ".\(fileName).primuse-backup-\(nonce)"
            let stagingPath = ((directory.isEmpty ? "/" : directory) as NSString)
                .appendingPathComponent(stagingName)
            let backupPath = ((directory.isEmpty ? "/" : directory) as NSString)
                .appendingPathComponent(backupName)

            var originalMoved = false
            do {
                try await Self.awaitRequest { activity in
                    try await client.uploadItem(at: localURL, toPath: stagingPath) { _ in
                        activity.noteProgress()
                    }
                }
                let attributes = try await Self.awaitRequest { _ in
                    try await client.attributesOfItem(atPath: relativePath)
                }
                let size = (attributes[.fileSizeKey] as? Int64)
                    ?? (attributes[.fileSizeKey] as? Int).map(Int64.init)
                    ?? 0
                let modifiedDate = attributes[.contentModificationDateKey] as? Date
                let current = EmbeddedMetadataRemoteFileState(
                    fileSize: size,
                    modifiedDate: modifiedDate,
                    revision: Self.fileRevision(size: size, modifiedDate: modifiedDate)
                )
                guard expected.matches(current) else {
                    throw EmbeddedMetadataWritebackSourceError.conflict
                }

                // libsmb2's public rename intentionally refuses to replace an
                // existing target. Move the original to a recoverable
                // same-folder backup, publish the fully uploaded staging file,
                // then remove the backup.
                try await Self.awaitRequest { _ in
                    try await client.moveItem(atPath: relativePath, toPath: backupPath)
                }
                originalMoved = true
                do {
                    try await Self.awaitRequest { _ in
                        try await client.moveItem(atPath: stagingPath, toPath: relativePath)
                    }
                    originalMoved = false
                } catch {
                    // A publish that ran out of time may still be carried out,
                    // and its session is still busy with it, so no restore can
                    // be sent on that session.
                    if Self.isAbandonedRequest(error) {
                        self.retireClientIfRequestAbandoned(error)
                        throw SourceError.connectionFailed(
                            "SMB publish did not finish and the original remains at \(backupPath): \(error.localizedDescription)"
                        )
                    }
                    do {
                        try await Self.awaitRequest { _ in
                            try await client.moveItem(atPath: backupPath, toPath: relativePath)
                        }
                        originalMoved = false
                    } catch let restoreError {
                        self.retireClientIfRequestAbandoned(restoreError)
                        throw SourceError.connectionFailed(
                            "SMB publish failed and the original remains at \(backupPath): \(restoreError.localizedDescription)"
                        )
                    }
                    throw error
                }
                do {
                    try await Self.awaitRequest { _ in
                        try await client.removeFile(atPath: backupPath)
                    }
                } catch {
                    self.retireClientIfRequestAbandoned(error)
                    // Publication is already complete; a hidden recovery copy
                    // is preferable to reporting a failed write and retrying it.
                    plog("⚠️ SMB metadata writeback left recovery backup at \(backupPath): \(error.localizedDescription)")
                }
            } catch {
                // This path never went through the retrying wrapper, so it has
                // to retire a session left mid-request itself, before any
                // clean-up could send another request on it.
                self.retireClientIfRequestAbandoned(error)
                if !originalMoved, self.client === client {
                    do {
                        try await Self.awaitRequest { _ in
                            try await client.removeFile(atPath: stagingPath)
                        }
                    } catch {
                        self.retireClientIfRequestAbandoned(error)
                    }
                }
                throw error
            }
        }
    }

    func invalidateMetadataWritebackCache(for path: String) async {
        let normalizedPath = Self.normalizeRemotePath(path)
        try? FileManager.default.removeItem(
            at: cacheDirectory.appendingPathComponent(Self.cacheFileName(for: normalizedPath))
        )
    }

    /// AMSMB2's `uploadItem` intentionally uses create-exclusive semantics,
    /// so writing a scraped sidecar for a second time fails with EEXIST /
    /// STATUS_OBJECT_NAME_COLLISION. Create first to keep the normal path
    /// efficient, then use the library's offset-zero write API to truncate and
    /// replace an existing file on that same serialized SMB connection.
    private func uploadOrOverwrite(
        client: SMB2Manager,
        localURL: URL,
        data: Data,
        relativePath: String
    ) async throws {
        do {
            try await Self.awaitRequest { activity in
                try await client.uploadItem(at: localURL, toPath: relativePath) { _ in
                    activity.noteProgress()
                }
            }
        } catch {
            if let denial = MetadataWriteFailurePolicy.denial(error) { throw denial }
            let nsError = error as NSError
            guard nsError.domain == NSPOSIXErrorDomain,
                  nsError.code == Int(EEXIST) else {
                throw error
            }
            do {
                try await Self.awaitRequest { activity in
                    try await client.append(data: data, toPath: relativePath, offset: 0, progress: { _ in
                        activity.noteProgress()
                    })
                }
            } catch {
                throw MetadataWriteFailurePolicy.denial(error) ?? error
            }
        }
    }

    private nonisolated static func fileRevision(size: Int64, modifiedDate: Date?) -> String? {
        guard let modifiedDate else { return nil }
        return "smb:\(size):\(Int64(modifiedDate.timeIntervalSince1970 * 1_000))"
    }

    func deleteFile(at path: String) async throws {
        let normalizedPath = Self.normalizeRemotePath(path)
        let resolvedPath = try resolve(path: normalizedPath)

        guard case let .share(shareName, relativePath) = resolvedPath else {
            throw SourceError.connectionFailed("SMB share not selected")
        }

        try await runWithRetry("delete", at: normalizedPath) {
            let client = try await self.ensureConnectedShare(named: shareName)
            do {
                try await Self.awaitRequest { _ in
                    try await client.removeItem(atPath: relativePath)
                }
            } catch {
                let ns = error as NSError
                if ns.domain == NSPOSIXErrorDomain {
                    switch ns.code {
                    case Int(ENOENT): throw SourceError.fileNotFound(normalizedPath)
                    case Int(EACCES), Int(EPERM): throw SourceFileMutationError.permissionDenied
                    case Int(EROFS): throw SourceFileMutationError.readOnly
                    default: break
                    }
                }
                throw error
            }
        }
    }

    private func scanDirectory(
        path: String,
        continuation: AsyncThrowingStream<RemoteFileItem, Error>.Continuation
    ) async throws {
        try Task.checkCancellation()
        let items = try await listFiles(at: path)
        let sidecarIndex = SidecarHintResolver.DirectoryIndex(items)

        for item in items {
            try Task.checkCancellation()
            if item.isDirectory {
                try await scanDirectory(path: item.path, continuation: continuation)
            } else if let scannable = SidecarHintResolver.scannableItem(
                item,
                index: sidecarIndex
            ) {
                continuation.yield(scannable)
            }
        }
    }

    private func ensureServerConnection() async throws -> SMB2Manager {
        if let client {
            return client
        }

        let client = try makeClient(lane: "foreground")
        self.client = client
        return client
    }

    private func ensureBackgroundServerConnection() async throws -> SMB2Manager {
        if let backgroundClient {
            return backgroundClient
        }

        let client = try makeClient(lane: "background")
        self.backgroundClient = client
        return client
    }

    private func makeClient(lane: String) throws -> SMB2Manager {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let serverURL = try Self.buildSMBUrl(host: trimmedHost, port: port)
        plog("ℹ️ SMB \(lane) connecting to \(serverURL.absoluteString) (original host: \(trimmedHost))")

        let cleanUser = NetworkCredentialPolicy.username(username)
        let cleanPassword = NetworkCredentialPolicy.password(password)
        if cleanUser.count != username.count {
            plog("⚠️ SMB username trimmed surrounding whitespace: \(username.count)→\(cleanUser.count)")
        }

        // AMSMB2/libsmb2 的访客登录约定是 guest + 空密码。直接传空用户名在部分
        // Samba / NAS 上会被当成缺失凭据而拒绝，而不是映射到 guest account。
        let isGuest = cleanUser.isEmpty && cleanPassword.isEmpty
        let credential = URLCredential(
            user: isGuest ? "guest" : cleanUser,
            password: cleanPassword,
            persistence: .forSession
        )

        guard let client = SMB2Manager(url: serverURL, credential: credential) else {
            throw SourceError.connectionFailed("Invalid SMB server configuration")
        }
        // AMSMB2 must never be the one that gives up on a request; every call
        // goes through `awaitRequest`, which applies the real deadline.
        client.timeout = RemoteRequestDeadline.libraryTimeout
        return client
    }

    private func ensureConnectedShare(named shareName: String) async throws -> SMB2Manager {
        let normalizedShareName = Self.normalizeShareName(shareName)
        guard normalizedShareName.isEmpty == false else {
            throw SourceError.connectionFailed("SMB share not selected")
        }

        try Task.checkCancellation()
        let client = try await ensureServerConnection()
        if connectedShareName == normalizedShareName {
            return client
        }

        // libsmb2 keeps a single tree-connect per session, so switching shares
        // requires explicitly disconnecting the previous one first.
        if connectedShareName != nil {
            connectedShareName = nil
            do {
                try await Self.awaitRequest { _ in try await client.disconnectShare() }
            } catch {
                // A failed disconnect is otherwise harmless, but a session
                // left mid-request must not carry the next connect.
                if Self.isAbandonedRequest(error) {
                    retireClientIfRequestAbandoned(error)
                    throw error
                }
            }
        }

        do {
            try await Self.awaitRequest { _ in
                try await client.connectShare(name: normalizedShareName)
            }
            try Task.checkCancellation()
        } catch {
            if !OperationCancellationPolicy.isCancellation(error) {
                plog("⚠️ SMB foreground connectShare failed host=\(host):\(port) error=\(SMBURLPolicy.errorSummary(error))")
            }
            retireClientIfRequestAbandoned(error)
            await invalidateConnection()
            throw error
        }
        connectedShareName = normalizedShareName
        plog("✅ SMB foreground connected share on \(host):\(port)")
        return client
    }

    private func ensureBackgroundConnectedShare(
        named shareName: String
    ) async throws -> SMB2Manager {
        let normalizedShareName = Self.normalizeShareName(shareName)
        guard normalizedShareName.isEmpty == false else {
            throw SourceError.connectionFailed("SMB share not selected")
        }

        try Task.checkCancellation()
        let client = try await ensureBackgroundServerConnection()
        if backgroundConnectedShareName == normalizedShareName {
            return client
        }
        if backgroundConnectedShareName != nil {
            backgroundConnectedShareName = nil
            do {
                try await Self.awaitRequest { _ in try await client.disconnectShare() }
            } catch {
                if Self.isAbandonedRequest(error) {
                    retireBackgroundClientIfRequestAbandoned(error)
                    throw error
                }
            }
        }
        do {
            try await Self.awaitRequest { _ in
                try await client.connectShare(name: normalizedShareName)
            }
            try Task.checkCancellation()
        } catch {
            retireBackgroundClientIfRequestAbandoned(error)
            await invalidateBackgroundConnection()
            throw error
        }
        backgroundConnectedShareName = normalizedShareName
        return client
    }

    private func rawListShares() async throws -> [(name: String, comment: String)] {
        try Task.checkCancellation()
        let client = try await ensureServerConnection()
        do {
            let shares = try await Self.awaitRequest { _ in
                try await client.listShares(enumerateHidden: true)
            }
            try Task.checkCancellation()
            let visible = shares.filter { Self.isUserVisibleShare($0.name) }.count
            plog("✅ SMB foreground listShares succeeded host=\(host):\(port) total=\(shares.count) visible=\(visible)")
            return shares
        } catch {
            if !OperationCancellationPolicy.isCancellation(error) {
                plog("⚠️ SMB foreground listShares failed host=\(host):\(port) error=\(SMBURLPolicy.errorSummary(error))")
            }
            retireClientIfRequestAbandoned(error)
            await invalidateConnection()
            throw error
        }
    }

    /// Drop the cached client and tree-connect so the next call re-handshakes
    /// from scratch. Called when a request fails with a transient error.
    private func invalidateConnection() async {
        if let client, connectedShareName != nil {
            await Self.closeShare(on: client, lane: "foreground")
        }
        connectedShareName = nil
        client = nil
    }

    private func invalidateBackgroundConnection() async {
        if let backgroundClient, backgroundConnectedShareName != nil {
            await Self.closeShare(on: backgroundClient, lane: "background")
        }
        backgroundConnectedShareName = nil
        backgroundClient = nil
    }

    /// Ends the share on a session that is being dropped. A disconnect that
    /// does not finish in time leaves the session mid-request, so it is
    /// retired instead of released (see `SMBSessionDisposalPolicy`).
    private static func closeShare(on session: SMB2Manager, lane: String) async {
        do {
            try await awaitRequest { _ in try await session.disconnectShare() }
        } catch {
            if isAbandonedRequest(error) {
                retire(session, lane: lane)
            }
        }
    }

    /// Every AMSMB2 call goes through here. The session itself never gives up
    /// on a request (`RemoteRequestDeadline.libraryTimeout`); this stops waiting
    /// after AMSMB2's former 60 s of silence and reports `ETIMEDOUT`, and the
    /// callers' existing handling retires the still busy session.
    private static func awaitRequest<T: Sendable>(
        stallTimeout: TimeInterval = RemoteRequestDeadline.standardStallTimeout,
        _ operation: @escaping @Sendable (RemoteRequestDeadline.Activity) async throws -> T
    ) async throws -> T {
        try await RemoteRequestDeadline.run(stallTimeout: stallTimeout, operation: operation)
    }

    /// Stops using — without closing — a session whose request may still be
    /// queued inside libsmb2. Closing or releasing such a session is what turns
    /// the queued callback into a jump through a freed directory handle.
    private func retireClientIfRequestAbandoned(_ error: Error) {
        guard let client, Self.isAbandonedRequest(error) else { return }
        Self.retire(client, lane: "foreground")
        self.client = nil
        connectedShareName = nil
    }

    private func retireBackgroundClientIfRequestAbandoned(_ error: Error) {
        guard let backgroundClient, Self.isAbandonedRequest(error) else { return }
        Self.retire(backgroundClient, lane: "background")
        self.backgroundClient = nil
        backgroundConnectedShareName = nil
    }

    private static func retire(_ session: SMB2Manager, lane: String) {
        let held = RemoteRetiredSessions.shared.retire(session)
        plog("⚠️ SMB \(lane) session retired after an abandoned request (held: \(held))")
    }

    private static func isAbandonedRequest(_ error: Error) -> Bool {
        let nsError = error as NSError
        return SMBSessionDisposalPolicy.mayHaveAbandonedRequest(
            errorDomain: nsError.domain,
            errorCode: nsError.code
        )
    }

    /// Run an SMB request, retrying once on a fresh session if the first attempt leaves the
    /// session unusable (see `SMBLocationFailurePolicy`). `operation` and `location` name the
    /// request in the log with sanitized location features, and key the per-location cooldown:
    /// a location that keeps answering an empty reply on a fresh session is not reconnected for
    /// again for a while; a plain answer ("not found") after the retry no longer drops the session.
    private func runWithRetry<T: Sendable>(
        _ operation: String, at location: String? = nil, _ block: () async throws -> T
    ) async throws -> T {
        try await withSerializedOperation { try await self.retrying(.foreground, operation, location, block) }
    }

    private func runBackgroundWithRetry<T: Sendable>(
        _ operation: String, at location: String? = nil, _ block: () async throws -> T
    ) async throws -> T {
        try await withSerializedBackgroundOperation { try await self.retrying(.background, operation, location, block) }
    }

    /// 前台、后台预取、标签读取三条车道各有自己的会话；重试规则一样，断开和退役各走各的。
    private enum RetryLane {
        case foreground
        case background
        case metadata(MetadataLane)

        var name: String {
            switch self {
            case .foreground: "foreground"
            case .background: "background"
            case .metadata(let lane): "metadata\(lane.index)"
            }
        }
    }

    private func retrying<T: Sendable>(
        _ lane: RetryLane, _ operation: String, _ location: String?, _ block: () async throws -> T
    ) async throws -> T {
        let place = location ?? ""
        // 读写按偏移量来：读到文件末尾以后也会答空回执，那只是这一段，不能让整个文件冷却十分钟（播放会跟着失败）。
        let keysByLocation = operation != "read" && operation != "write"
        var firstWasEmptyReply: Bool?
        while true {
            do {
                try Task.checkCancellation()
                let value = try await block()
                if firstWasEmptyReply != nil, keysByLocation { failureLedger.forget(operation: operation, location: place) }
                lastCompletedOperation[lane.name] = operation
                return value
            } catch is CancellationError {
                await invalidate(lane)
                throw CancellationError()
            } catch {
                retireIfRequestAbandoned(lane, error)
                let ns = error as NSError
                guard let firstEmpty = firstWasEmptyReply else {
                    switch SMBLocationFailurePolicy.firstFailure(
                        errorDomain: ns.domain, errorCode: ns.code,
                        coolingDown: keysByLocation && failureLedger.isCoolingDown(operation: operation, location: place)
                    ) {
                    case .reconnectAndRetry where mayReconnect(lane):
                        firstWasEmptyReply = SMBLocationFailurePolicy.isEmptyReply(errorDomain: ns.domain, errorCode: ns.code)
                        plog("⚠️ SMB \(lane.name) recoverable error \(ns.domain)(\(ns.code)), reconnecting: "
                             + ns.localizedDescription + logLabel(operation, place)
                             + " after=\(lastCompletedOperation[lane.name] ?? "-")")
                        await invalidate(lane)
                        continue
                    case .failUnreadable:
                        throw RemoteLocationUnreadableError(path: place, operation: operation)
                    case .reconnectAndRetry, .fail:
                        throw Self.mapSMBError(error, listingPath: operation == "list" ? place : nil)
                    }
                }
                let outcome = SMBLocationFailurePolicy.retryFailure(
                    errorDomain: ns.domain, errorCode: ns.code, firstWasEmptyReply: firstEmpty
                )
                plog("⚠️ SMB \(lane.name) retry failed \(ns.domain)(\(ns.code))" + logLabel(operation, place)
                     + (outcome.invalidatesConnection ? "" : ", session kept"))
                if outcome.recordsCooldown, keysByLocation { failureLedger.recordUnreadable(operation: operation, location: place) }
                if outcome.invalidatesConnection { await invalidate(lane) }
                if outcome.isUnreadableLocation, keysByLocation { throw RemoteLocationUnreadableError(path: place, operation: operation) }
                throw Self.mapSMBError(error, listingPath: operation == "list" ? place : nil)
            }
        }
    }

    /// 标签读取的车道退役攒多了会整体停用，停用以后不再为它重连（`fetchMetadataRange` 改走后台那一条）。
    private func mayReconnect(_ lane: RetryLane) -> Bool {
        if case .metadata = lane { return !metadataLanesDisabled }
        return true
    }

    private func invalidate(_ lane: RetryLane) async {
        switch lane {
        case .foreground: await invalidateConnection()
        case .background: await invalidateBackgroundConnection()
        case .metadata(let metadataLane): await invalidateMetadataConnection(metadataLane)
        }
    }

    private func retireIfRequestAbandoned(_ lane: RetryLane, _ error: Error) {
        switch lane {
        case .foreground: retireClientIfRequestAbandoned(error)
        case .background: retireBackgroundClientIfRequestAbandoned(error)
        case .metadata(let metadataLane): retireMetadataClientIfRequestAbandoned(metadataLane, error)
        }
    }

    /// 日志里的操作名和脱敏的位置特征。完整特征每个位置只记一次，之后只记短哈希。
    private func logLabel(_ operation: String, _ location: String) -> String {
        guard !location.isEmpty else { return " [\(operation)]" }
        let key = SMBLocationCooldownLedger.key(operation: operation, location: location)
        guard loggedLocationKeys.count < 512, loggedLocationKeys.insert(key).inserted else {
            return " [\(operation) id=\(RemoteLocationFingerprint.key(location))]"
        }
        return " [\(operation) \(RemoteLocationFingerprint.describe(location))]"
    }

    private func withSerializedOperation<T: Sendable>(
        _ operation: () async throws -> T
    ) async throws -> T {
        await operationGate.acquire()
        do {
            let result = try await operation()
            await operationGate.release()
            return result
        } catch {
            await operationGate.release()
            throw error
        }
    }

    private func withSerializedBackgroundOperation<T: Sendable>(
        _ operation: () async throws -> T
    ) async throws -> T {
        await backgroundOperationGate.acquire()
        do {
            let result = try await operation()
            await backgroundOperationGate.release()
            return result
        } catch {
            await backgroundOperationGate.release()
            throw error
        }
    }

    /// `listingPath`：列这个文件夹时出的错。「没有这个文件夹」和其他连接器一样报成路径不在（扫描据此丢掉没了的子文件夹，
    /// 而不是一直留着重来）；「没有权限」是登录好了、只是这一个文件夹不让读（扫描跳过它），不再报成认证失败。
    nonisolated static func mapSMBError(_ error: Error, listingPath: String? = nil) -> Error {
        if error is CancellationError || SourceNetworkFailurePolicy.isNetworkFailure(error) {
            return error
        }
        if error is SourceError { return error }
        if error is SourceFileMutationError { return error }
        if error is EmbeddedMetadataWritebackSourceError { return error }
        if let listingPath, let failure = RemoteLocationUnreadableError.listingFailure(error, path: listingPath) {
            return failure
        }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain {
            switch ns.code {
            case Int(EACCES), Int(EPERM):
                return SourceError.authenticationFailed
            case Int(ENOENT):
                return SourceError.connectionFailed(String(localized: "smb_error_not_found"))
            case Int(ENODATA):
                return SourceError.connectionFailed(
                    "SMB: \(String(localized: "source_diag_advice_invalid_response"))"
                )
            default: break
            }
        }
        return SourceError.connectionFailed("SMB: \(ns.localizedDescription)")
    }

    private static func isUserVisibleShare(_ name: String) -> Bool {
        SMBURLPolicy.isUserVisibleShare(name)
    }

    private static func isUserVisibleEntry(_ name: String) -> Bool {
        SMBURLPolicy.isUserVisibleEntry(name)
    }

    private func resolve(path: String) throws -> ResolvedPath {
        switch SMBURLPolicy.resolvePath(path, configuredShare: sharePath) {
        case .serverRoot:
            return .serverRoot
        case let .share(name, relativePath):
            return .share(name: name, relativePath: relativePath)
        }
    }

    private static func normalizeShareName(_ shareName: String) -> String {
        SMBURLPolicy.normalizeShareName(shareName)
    }

    private static func normalizeRemotePath(_ path: String) -> String {
        SMBURLPolicy.normalizeRemotePath(path)
    }

    private static func appendPathComponent(_ component: String, to path: String) -> String {
        SMBURLPolicy.appendPathComponent(component, to: path)
    }

    private static func cacheFileName(for path: String) -> String {
        CacheFileNamePolicy.make(path: normalizeRemotePath(path))
    }

    // MARK: - SMB URL Construction

    private static func buildSMBUrl(host: String, port: Int) throws -> URL {
        var connectHost = host
        if SMBURLPolicy.isIPv6Literal(host) {
            if let hostname = reverseResolve(ipv6: host) {
                plog("ℹ️ SMB: Reverse DNS '\(host)' → '\(hostname)'")
                if let ipv4 = forwardResolveIPv4(hostname) {
                    plog("ℹ️ SMB: Resolved '\(hostname)' → '\(ipv4)'")
                    connectHost = ipv4
                } else {
                    plog("ℹ️ SMB: No IPv4 for '\(hostname)', using hostname directly")
                    connectHost = hostname
                }
            } else {
                plog("⚠️ SMB: Reverse DNS failed for '\(host)', using bracketed IPv6")
            }
        }
        guard let url = SMBURLPolicy.serverURL(connectHost: connectHost, port: port) else {
            throw SourceError.connectionFailed("Invalid SMB server configuration")
        }
        return url
    }

    private static func forwardResolveIPv4(_ hostname: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM

        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(hostname, nil, &hints, &result)
        defer { if result != nil { freeaddrinfo(result) } }

        guard status == 0, let addrInfo = result else { return nil }

        var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(
            addrInfo.pointee.ai_addr,
            socklen_t(addrInfo.pointee.ai_addrlen),
            &buf,
            socklen_t(buf.count),
            nil,
            0,
            NI_NUMERICHOST
        ) == 0 else {
            return nil
        }

        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func reverseResolve(ipv6 address: String) -> String? {
        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        guard inet_pton(AF_INET6, address, &addr.sin6_addr) == 1 else { return nil }

        var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getnameinfo(
                    sockPtr,
                    socklen_t(MemoryLayout<sockaddr_in6>.size),
                    &buf,
                    socklen_t(buf.count),
                    nil,
                    0,
                    0
                )
            }
        }
        guard rc == 0 else { return nil }
        let name = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return name.contains(":") ? nil : name
    }
}
