import Foundation
import PrimuseKit
import SFTPKit

actor SFTPSource: MusicSourceConnector, EmbeddedMetadataWritebackAdapter, PathFileRenameConnector {
    let sourceID: String
    nonisolated let supportsSidecarWriting = true

    private let host: String
    private let port: Int
    private let basePath: String?
    private let username: String
    private let secret: String
    private let authType: SourceAuthType

    private var sftp: SFTPClient?
    private var connectTask: Task<Void, Error>?
    private var verifiedRouteGeneration: UInt64?
    private var rootPath: String = "/"
    private let cacheDirectory: URL

    /// 标签读取专用的独立 SFTP 会话池（最多 3 条，闲置 60 秒自动关闭），避免批量扫描补读标签与播放区间读争抢单条 `sftp-server` 顺序队列。
    private var metadataChannels: [SFTPClient] = []
    private var metadataChannelCursor = 0
    private var isOpeningMetadataChannel = false
    private var lastMetadataReadAt: Date?
    private var metadataIdleTask: Task<Void, Never>?
    private static let metadataChannelLimit = 3
    private static let metadataIdleTimeout: TimeInterval = 60

    init(
        sourceID: String,
        host: String,
        port: Int? = nil,
        basePath: String? = nil,
        username: String,
        secret: String,
        authType: SourceAuthType
    ) {
        self.sourceID = sourceID
        self.host = host
        self.port = port ?? 22
        self.basePath = basePath
        self.username = username
        self.secret = secret
        self.authType = authType

        let cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("primuse_sftp_cache")
            .appendingPathComponent(sourceID)
            .appendingPathComponent(MusicSourceSecurityRevision.cacheNamespace(for: sourceID))
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        self.cacheDirectory = cacheDirectory
    }

    func connect() async throws {
        let routeGeneration = await SourceConnectionRuntime.shared.routeGeneration()
        if let sftp, await sftp.isActive {
            guard SourceSessionRouteValidation.needsRevalidation(
                verifiedGeneration: verifiedRouteGeneration, currentGeneration: routeGeneration
            ) else { return }
            await closeCurrentConnection()
        }
        if sftp != nil {
            await closeCurrentConnection()
        }
        if let connectTask {
            try await connectTask.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.establishConnection()
        }
        connectTask = task
        defer { connectTask = nil }
        try await task.value
    }

    private func makeClientConfiguration() throws -> SFTPClientConfiguration {
        let authMethod = try Self.authenticationMethod(
            username: username,
            secret: secret,
            authType: authType
        )
        let cipherPref: SFTPCipherPreference =
            SFTPTransportCompatibilityPolicy.connectionProfile == .aes128CTR ? .preferAESCTR : .automatic

        let pinHost = host
        let pinPort = port
        let pinKey = "primuse_sftp_hostkey_v1.\(pinHost.lowercased()):\(pinPort)"

        return SFTPClientConfiguration(
            host: host,
            port: port,
            authentication: authMethod,
            hostKeyValidator: { hostKey in
                let current = hostKey.sha256FingerprintHex
                let defaults = UserDefaults.standard
                if let pinned = defaults.string(forKey: pinKey) {
                    if pinned != current {
                        throw SFTPError.hostKeyMismatch(
                            host: pinHost,
                            port: pinPort,
                            expected: pinned,
                            actual: current
                        )
                    }
                } else {
                    defaults.set(current, forKey: pinKey)
                }
            },
            cipherPreference: cipherPref
        )
    }

    private func establishConnection() async throws {
        let config = try makeClientConfiguration()
        let newSFTP = SFTPClient(configuration: config)

        var stage = "connect"
        do {
            plog("[SFTP] stage=connect endpoint=\(host):\(port)")
            try await newSFTP.connect()
            stage = "resolve-root"
            let resolvedRoot = try await resolveRootPath(using: newSFTP)
            stage = "list-root"
            _ = try await newSFTP.listDirectory(resolvedRoot)
            try Task.checkCancellation()
            sftp = newSFTP
            rootPath = resolvedRoot
            verifiedRouteGeneration = await SourceConnectionRuntime.shared.routeGeneration()
            plog("[SFTP] stage=ready endpoint=\(host):\(port)")
        } catch {
            plog(Self.connectionFailureLog(stage: stage, error: error))
            await newSFTP.close()
            throw Self.connectionError(error)
        }
    }

    private nonisolated static func connectionFailureLog(
        stage: String,
        error: Error
    ) -> String {
        "[SFTP] stage=\(stage) failed type=\(String(reflecting: type(of: error))) detail=\(String(describing: error))"
    }

    private nonisolated static func connectionError(_ error: Error) -> Error {
        if let sftpErr = error as? SFTPError {
            switch sftpErr {
            case .authenticationFailed, .invalidPassphrase:
                return SourceError.authenticationFailed
            case .hostKeyMismatch(let h, let p, _, _):
                return SourceError.connectionFailed("SSH host key changed for \(h):\(p)")
            case .keyExchangeFailed:
                return SourceError.connectionFailed(
                    "SSH key exchange failed because the server and client have no compatible algorithms"
                )
            case .protocolError(let msg):
                return SourceError.connectionFailed("SSH protocol error: \(msg)")
            case .timeout:
                return SourceError.timeout
            default:
                break
            }
        }
        return error
    }

    func disconnect() async {
        connectTask?.cancel()
        connectTask = nil
        await closeCurrentConnection()
    }

    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        var completedRetryAttempts = 0

        while true {
            do {
                try await connect()
                guard let sftp else {
                    throw SourceError.connectionFailed("Not connected")
                }
                let remotePath = try resolvedRemotePath(for: path)
                let listings = try await sftp.listDirectory(remotePath)
                let items = listings.compactMap { item -> RemoteFileItem? in
                    guard item.filename != ".", item.filename != ".." else { return nil }
                    guard let childPath = RemotePathScopePolicy(rootPath: rootPath)
                        .resolvedPath(forStoredPath: joinedPath(parent: remotePath, child: item.filename)) else {
                        return nil
                    }
                    let isDir = item.isDirectory
                    let modifiedDate = item.attributes.modificationTime
                    let size = Int64(item.attributes.size ?? 0)
                    return RemoteFileItem(
                        name: item.filename,
                        path: childPath,
                        isDirectory: isDir,
                        size: size,
                        modifiedDate: modifiedDate,
                        revision: Self.fileRevision(size: size, modifiedDate: modifiedDate)
                    )
                }
                .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
                return items
            } catch {
                if OperationCancellationPolicy.isCancellation(error) {
                    await closeCurrentConnection()
                    throw CancellationError()
                }

                let outcome: RemoteDirectoryListingOutcome = Self.isPermanentDirectoryError(error)
                    ? .permanentFailure
                    : .retryableFailure
                switch RemoteDirectoryRecoveryPolicy.decision(
                    outcome: outcome,
                    completedRetryAttempts: completedRetryAttempts,
                    emptyNeedsFreshConfirmation: false
                ) {
                case .retryFreshConnection:
                    completedRetryAttempts += 1
                    await closeCurrentConnection()
                case .accept:
                    throw Self.connectionError(error)
                case .fail:
                    if outcome == .retryableFailure {
                        await closeCurrentConnection()
                    }
                    throw Self.listingError(error, path: path)
                }
            }
        }
    }

    private func closeCurrentConnection() async {
        let staleSFTP = sftp
        let staleChannels = metadataChannels
        sftp = nil
        verifiedRouteGeneration = nil
        rootPath = "/"
        metadataChannels.removeAll()
        metadataChannelCursor = 0
        metadataIdleTask?.cancel()
        metadataIdleTask = nil
        for channel in staleChannels {
            await channel.close()
        }
        if let staleSFTP {
            await staleSFTP.close()
        }
    }

    nonisolated static func listingError(_ error: Error, path: String) -> Error {
        if let status = error as? SFTPStatusError {
            if status.code == .permissionDenied { return RemoteLocationUnreadableError.accessDenied(path) }
            if status.code == .noSuchFile || status.code == .noSuchPath { return SourceError.pathNotFound(path) }
        }
        return connectionError(error)
    }

    private nonisolated static func isPermanentDirectoryError(_ error: Error) -> Bool {
        if let sftpErr = error as? SFTPError {
            switch sftpErr {
            case .hostKeyMismatch, .keyExchangeFailed, .authenticationFailed,
                 .invalidPassphrase, .unsupportedKeyFormat, .invalidConfiguration:
                return true
            case .transportError, .channelClosed, .timeout, .protocolError:
                return false
            }
        }
        if let status = error as? SFTPStatusError {
            return status.code == .noSuchFile || status.code == .noSuchPath || status.code == .permissionDenied
        }
        if let sourceError = error as? SourceError {
            switch sourceError {
            case .authenticationFailed, .credentialUnavailable, .pathNotFound, .fileNotFound:
                return true
            case .connectionFailed, .timeout:
                return false
            }
        }
        if error is SourceConnectionTerminalError {
            return true
        }
        return false
    }

    func localURL(for path: String) async throws -> URL {
        guard let sftp else {
            throw SourceError.connectionFailed("Not connected")
        }

        let remotePath = try resolvedRemotePath(for: path)
        let localURL = cacheDirectory.appendingPathComponent(safeCacheFileName(for: remotePath))

        if FileManager.default.fileExists(atPath: localURL.path) {
            return localURL
        }

        let tempURL = cacheDirectory.appendingPathComponent(
            "\(safeCacheFileName(for: remotePath)).part-\(UUID().uuidString)"
        )
        do {
            try await sftp.download(remotePath, to: tempURL)
            if FileManager.default.fileExists(atPath: localURL.path) {
                try? FileManager.default.removeItem(at: tempURL)
            } else {
                try FileManager.default.moveItem(at: tempURL, to: localURL)
            }
            return localURL
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }

    func writeFile(data: Data, to path: String) async throws {
        guard let sftp else {
            throw SourceError.connectionFailed("Not connected")
        }
        let destination = try resolvedRemotePath(for: path)
        let staging = Self.stagingPath(for: destination)
        do {
            try await sftp.writeData(data, to: staging)
            try await sftp.rename(from: staging, to: destination, overwrite: true)
        } catch {
            try? await sftp.removeFile(staging)
            throw error
        }
        await invalidateMetadataWritebackCache(for: path)
    }

    func metadataWritebackState(for path: String) async throws -> EmbeddedMetadataRemoteFileState {
        guard let sftp else {
            throw SourceError.connectionFailed("Not connected")
        }
        let attributes = try await sftp.stat(try resolvedRemotePath(for: path))
        let size = Int64(attributes.size ?? 0)
        let modifiedDate = attributes.modificationTime
        return EmbeddedMetadataRemoteFileState(
            fileSize: size,
            modifiedDate: modifiedDate,
            revision: Self.fileRevision(size: size, modifiedDate: modifiedDate)
        )
    }

    func replaceMetadataFile(
        at path: String,
        with localURL: URL,
        expected: EmbeddedMetadataRemoteFileState
    ) async throws {
        guard let sftp else {
            throw SourceError.connectionFailed("Not connected")
        }
        let destination = try resolvedRemotePath(for: path)
        let staging = Self.stagingPath(for: destination)
        do {
            try await sftp.upload(from: localURL, to: staging)
            let current = try await metadataWritebackState(for: path)
            guard expected.matches(current) else {
                throw EmbeddedMetadataWritebackSourceError.conflict
            }
            try await sftp.rename(from: staging, to: destination, overwrite: true)
        } catch {
            try? await sftp.removeFile(staging)
            throw error
        }
        await invalidateMetadataWritebackCache(for: path)
    }

    func invalidateMetadataWritebackCache(for path: String) async {
        guard let remotePath = try? resolvedRemotePath(for: path) else { return }
        try? FileManager.default.removeItem(
            at: cacheDirectory.appendingPathComponent(safeCacheFileName(for: remotePath))
        )
    }

    private nonisolated static func stagingPath(for destination: String) -> String {
        let parent = (destination as NSString).deletingLastPathComponent
        let name = (destination as NSString).lastPathComponent
        return (parent as NSString).appendingPathComponent(
            ".\(name).primuse-writeback-\(UUID().uuidString)"
        )
    }

    private nonisolated static func fileRevision(size: Int64, modifiedDate: Date?) -> String? {
        guard let modifiedDate else { return nil }
        return "sftp:\(size):\(Int64(modifiedDate.timeIntervalSince1970))"
    }

    func moveFileWithoutReplacing(from: String, to: String, expected: EmbeddedMetadataRemoteFileState) async throws {
        guard (from as NSString).deletingLastPathComponent == (to as NSString).deletingLastPathComponent else {
            throw SongFileRenameError.unsupported
        }
        try await connect()
        guard let sftp else { throw SourceError.connectionFailed("Not connected") }
        guard expected.matches(try await metadataWritebackState(for: from)) else {
            throw EmbeddedMetadataWritebackSourceError.conflict
        }
        try await sftp.rename(from: try resolvedRemotePath(for: from), to: try resolvedRemotePath(for: to), overwrite: false)
        await invalidateMetadataWritebackCache(for: from)
    }

    func canMutateDirectories() async -> Bool { true }

    func renameDirectory(at path: String, to newPath: String) async throws {
        guard (path as NSString).deletingLastPathComponent == (newPath as NSString).deletingLastPathComponent else {
            throw SourceFolderMutationError.unsupported
        }
        try await connect()
        guard let sftp else { throw SourceError.connectionFailed("Not connected") }
        let source = try resolvedRemotePath(for: path)
        let destination = try resolvedRemotePath(for: newPath)
        guard source != rootPath, source != "/" else { throw SourceFolderMutationError.unsupported }
        if (try? await sftp.stat(destination)) != nil {
            throw SourceFolderMutationError.destinationExists
        }
        try await sftp.rename(from: source, to: destination, overwrite: false)
    }

    func moveItem(at path: String, to newPath: String, isDirectory: Bool) async throws {
        try await connect()
        guard let sftp else { throw SourceError.connectionFailed("Not connected") }
        let source = try resolvedRemotePath(for: path)
        let destination = try resolvedRemotePath(for: newPath)
        guard source != rootPath, source != "/" else { throw SourceFolderMutationError.unsupported }
        if (try? await sftp.stat(destination)) != nil {
            throw SourceFolderMutationError.destinationExists
        }
        try await sftp.rename(from: source, to: destination, overwrite: false)
        if !isDirectory {
            await invalidateMetadataWritebackCache(for: path)
        }
    }

    func fileMutationRootPath() async throws -> String? {
        try await connect()
        return rootPath
    }

    func copyFileWithoutReplacing(at path: String, to newPath: String) async throws {
        try await connect()
        guard let sftp else { throw SourceError.connectionFailed("Not connected") }
        let source = try resolvedRemotePath(for: path)
        let destination = try resolvedRemotePath(for: newPath)
        let staging = Self.stagingPath(for: destination)
        let readHandle = try await sftp.openHandle(source, flags: .read)
        let writeHandle = try await sftp.openHandle(staging, flags: [.write, .create, .truncate])
        do {
            var offset: UInt64 = 0
            let window = 256 * 1024
            while true {
                try Task.checkCancellation()
                let chunk = try await sftp.read(handle: readHandle, offset: offset, length: window)
                if chunk.isEmpty { break }
                try await sftp.writeSingleChunk(handle: writeHandle, offset: offset, data: chunk[...])
                offset += UInt64(chunk.count)
                if chunk.count < window { break }
            }
            try await sftp.closeHandle(writeHandle)
            try? await sftp.closeHandle(readHandle)
            try await sftp.rename(from: staging, to: destination, overwrite: false)
        } catch {
            try? await sftp.closeHandle(writeHandle)
            try? await sftp.closeHandle(readHandle)
            try? await sftp.removeFile(staging)
            throw error
        }
    }

    func deleteDirectory(at path: String) async throws {
        try await connect()
        guard let sftp else { throw SourceError.connectionFailed("Not connected") }
        let remote = try resolvedRemotePath(for: path)
        guard remote != rootPath, remote != "/" else { throw SourceFolderMutationError.unsupported }
        try await removeTree(at: remote, using: sftp, depth: 0)
    }

    private func removeTree(at remotePath: String, using sftp: SFTPClient, depth: Int) async throws {
        guard depth < 64 else { throw SourceFolderMutationError.partiallyDeleted }
        let listings = try await sftp.listDirectory(remotePath)
        for item in listings where item.filename != "." && item.filename != ".." {
            let child = joinedPath(parent: remotePath, child: item.filename)
            if item.isDirectory {
                try await removeTree(at: child, using: sftp, depth: depth + 1)
            } else {
                try await sftp.removeFile(child)
            }
        }
        try await sftp.removeDirectory(remotePath)
    }

    func deleteFile(at path: String) async throws {
        guard let sftp else {
            throw SourceError.connectionFailed("Not connected")
        }
        do {
            try await sftp.removeFile(try resolvedRemotePath(for: path))
        } catch let status as SFTPStatusError {
            switch status.code {
            case .noSuchFile, .noSuchPath: throw SourceError.fileNotFound(path)
            case .permissionDenied: throw SourceFileMutationError.permissionDenied
            default: throw status
            }
        }
    }

    /// 服务器对「文件没了」和「上级文件夹没了」答的是同一个状态，接着看一眼上级文件夹和文件本身（见 `SongFileDeletingConnector`）。
    /// 都用删文件的那个会话看；中途重新连过就不算。
    func deleteSongFile(at path: String) async throws {
        guard let sftp else { throw SourceError.connectionFailed("Not connected") }
        let file = try resolvedRemotePath(for: path)
        do { try await deleteFile(at: path) } catch SourceError.fileNotFound {
            let problem = await Self.missingSongError(
                path, folder: { try await sftp.stat((file as NSString).deletingLastPathComponent) },
                file: { try await sftp.stat(file, followSymlinks: false) }
            )
            guard self.sftp === sftp else { throw SourceError.connectionFailed("Not connected") }
            throw problem
        }
    }

    /// 文件夹在，文件本身又恰好答「没有」，才算这首歌的文件没了。看文件时不跟着链接走：链接还在，删的就是它。
    nonisolated static func missingSongError(_ path: String, folder: @Sendable () async throws -> SFTPFileAttributes,
                                             file: @Sendable () async throws -> SFTPFileAttributes) async -> any Error {
        do {
            guard try await folder().isDirectory else { return SourceError.pathNotFound(path) }
            do { _ = try await file() } catch let status as SFTPStatusError where status.code == .noSuchFile {
                try Task.checkCancellation()
                return SourceError.fileNotFound(path)
            }
            return SourceError.connectionFailed(String(localized: "source_unavailable"))
        } catch {
            let problem = listingError(error, path: path)
            return problem is SFTPStatusError ? SourceError.connectionFailed(problem.localizedDescription) : problem
        }
    }

    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        guard length > 0 else { return Data() }
        guard let sftp else {
            throw SourceError.connectionFailed("Not connected")
        }
        return try await readRange(using: sftp, path: path, offset: offset, length: length)
    }

    func fetchMetadataRange(
        path: String,
        offset: Int64,
        length: Int64,
        intent: MetadataRangeReadIntent
    ) async throws -> Data {
        _ = intent
        guard length > 0 else { return Data() }
        try await connect()
        guard let channel = await metadataChannel() else {
            return try await fetchRange(path: path, offset: offset, length: length)
        }
        lastMetadataReadAt = Date()
        scheduleMetadataIdleClose()
        do {
            return try await readRange(using: channel, path: path, offset: offset, length: length)
        } catch {
            if !OperationCancellationPolicy.isCancellation(error) {
                metadataChannels.removeAll { $0 === channel }
                await channel.close()
            }
            throw error
        }
    }

    private func metadataChannel() async -> SFTPClient? {
        var active: [SFTPClient] = []
        for ch in metadataChannels {
            if await ch.isActive { active.append(ch) }
        }
        metadataChannels = active

        if metadataChannels.count < Self.metadataChannelLimit,
           !isOpeningMetadataChannel,
           let primary = sftp {
            isOpeningMetadataChannel = true
            defer { isOpeningMetadataChannel = false }
            do {
                let channel = SFTPClient(configuration: try makeClientConfiguration())
                try await channel.connect()
                guard self.sftp === primary else {
                    await channel.close()
                    return nil
                }
                metadataChannels.append(channel)
                return channel
            } catch {
                plog("[SFTP] metadata channel unavailable detail=\(String(describing: error))")
                return metadataChannels.isEmpty ? nil : nextMetadataChannel()
            }
        }
        return metadataChannels.isEmpty ? nil : nextMetadataChannel()
    }

    private func nextMetadataChannel() -> SFTPClient {
        let channel = metadataChannels[metadataChannelCursor % metadataChannels.count]
        metadataChannelCursor &+= 1
        return channel
    }

    private func scheduleMetadataIdleClose() {
        guard metadataIdleTask == nil else { return }
        metadataIdleTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.metadataIdleTimeout))
                guard let self else { return }
                if await self.closeMetadataChannelsIfIdle() { return }
            }
        }
    }

    private func closeMetadataChannelsIfIdle() async -> Bool {
        if metadataChannels.isEmpty {
            metadataIdleTask = nil
            return true
        }
        guard let lastMetadataReadAt,
              Date().timeIntervalSince(lastMetadataReadAt) >= Self.metadataIdleTimeout - 1 else {
            return false
        }
        metadataIdleTask = nil
        let channels = metadataChannels
        metadataChannels.removeAll()
        metadataChannelCursor = 0
        for channel in channels {
            await channel.close()
        }
        return true
    }

    private func readRange(
        using sftp: SFTPClient,
        path: String,
        offset: Int64,
        length: Int64
    ) async throws -> Data {
        let remotePath = try resolvedRemotePath(for: path)
        let actualOffset: UInt64
        let actualLength: Int
        if offset < 0 {
            let attrs = try await sftp.stat(remotePath)
            let total = Int64(attrs.size ?? 0)
            let start = max(0, total + offset)
            let avail = max(0, total - start)
            actualOffset = UInt64(start)
            actualLength = Int(min(length, avail, Int64(Int.max)))
        } else {
            actualOffset = UInt64(offset)
            actualLength = Int(min(length, Int64(Int.max)))
        }
        guard actualLength > 0 else { return Data() }
        return try await sftp.read(remotePath, offset: actualOffset, length: actualLength)
    }

    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        let localURL = try await localURL(for: path)
        return AsyncThrowingStream { continuation in
            Task {
                do {
                    let handle = try FileHandle(forReadingFrom: localURL)
                    defer { try? handle.close() }
                    while true {
                        let data = try autoreleasepool { try handle.read(upToCount: 64 * 1024) } ?? Data()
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
        AsyncThrowingStream { continuation in
            Task {
                do {
                    try await scanDirectory(at: path, continuation: continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    private func scanDirectory(
        at path: String,
        continuation: AsyncThrowingStream<RemoteFileItem, Error>.Continuation
    ) async throws {
        try Task.checkCancellation()
        let items = try await listFiles(at: path)
        let sidecarIndex = SidecarHintResolver.DirectoryIndex(items)
        for item in items {
            try Task.checkCancellation()
            if item.isDirectory {
                try await scanDirectory(at: item.path, continuation: continuation)
                continue
            }
            if let scannable = SidecarHintResolver.scannableItem(item, index: sidecarIndex) {
                continuation.yield(scannable)
            }
        }
    }

    private func resolveRootPath(using sftp: SFTPClient) async throws -> String {
        let requestedRoot: String
        if let basePath, basePath.isEmpty == false {
            requestedRoot = normalizedBasePath(basePath)
        } else {
            requestedRoot = "."
        }
        let resolved = try await sftp.realPath(requestedRoot)
        return RemotePathScopePolicy(rootPath: resolved.isEmpty ? "/" : resolved).rootPath
    }

    private func resolvedRemotePath(for path: String) throws -> String {
        guard let resolved = RemotePathScopePolicy(rootPath: rootPath)
            .resolvedPath(forStoredPath: path) else {
            throw SourceError.pathNotFound(path)
        }
        return resolved
    }

    private func joinedPath(parent: String, child: String) -> String {
        let normalizedParent = parent == "/" ? "" : parent.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let normalizedChild = child.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let combined = [normalizedParent, normalizedChild]
            .filter { $0.isEmpty == false }
            .joined(separator: "/")
        return "/" + combined
    }

    private func normalizedBasePath(_ path: String) -> String {
        path.hasPrefix("/") ? path : "/\(path)"
    }

    private func safeCacheFileName(for path: String) -> String {
        CacheFileNamePolicy.make(path: path)
    }

    private nonisolated static func authenticationMethod(
        username: String,
        secret: String,
        authType: SourceAuthType
    ) throws -> SFTPAuthentication {
        guard secret.isEmpty == false else {
            throw SourceError.authenticationFailed
        }
        switch authType {
        case .sshKey:
            return try keyAuthenticationMethod(username: username, key: secret)
        case .password, .none:
            guard username.isEmpty == false else {
                throw SourceError.authenticationFailed
            }
            return .password(username: username, password: secret)
        default:
            throw SourceError.authenticationFailed
        }
    }

    private nonisolated static func keyAuthenticationMethod(
        username: String,
        key: String
    ) throws -> SFTPAuthentication {
        guard username.isEmpty == false else {
            throw SourceError.authenticationFailed
        }
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let parsed = try SSHPrivateKey.parse(trimmedKey)
            return .privateKey(username: username, key: parsed)
        } catch {
            throw SourceConnectionTerminalError(
                message: String(localized: "source_ssh_key_type_unsupported")
            )
        }
    }
}
