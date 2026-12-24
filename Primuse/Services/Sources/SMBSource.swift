import Foundation
import PrimuseKit
import SMBKit

actor SMBSource: MusicSourceConnector, EmbeddedMetadataWritebackAdapter, PathFileRenameConnector {
    let sourceID: String
    nonisolated let supportsSidecarWriting = true
    private let host: String
    private let port: Int
    private let sharePath: String
    private let username: String
    private let password: String
    private let transportFactory: (@Sendable () -> any SMBTransport)?

    private var client: SMBClient?
    /// Playback prefetch uses a separate SMB TCP session so 1 MiB background
    /// prefetches never contend with latency-sensitive foreground decoder reads.
    private var backgroundClient: SMBClient?
    /// Tag backfill reads use a dedicated multi-credit SMB session with 60 s idle
    /// close so parallel tag inspection neither blocks foreground playback nor
    /// queues behind 1 MiB background prefetches. Falls back to `backgroundClient`
    /// if a NAS restricts concurrent per-user sessions.
    private var metadataClient: SMBClient?
    private var metadataLaneHasSucceeded = false
    private var metadataLaneDisabled = false
    private var lastMetadataReadAt: Date?
    private var metadataIdleTask: Task<Void, Never>?
    private static let metadataIdleTimeout: TimeInterval = 60

    private let cacheDirectory: URL
    private var failureLedger = SMBLocationCooldownLedger()
    private var loggedLocationKeys: Set<String> = []
    private var lastCompletedOperation: [String: String] = [:]

    private enum ResolvedPath {
        case serverRoot
        case share(name: String, relativePath: String)
    }

    private enum RetryLane: String {
        case foreground
        case background
        case metadata
    }

    init(
        sourceID: String,
        host: String,
        port: Int = 445,
        sharePath: String,
        username: String,
        password: String,
        transportFactory: (@Sendable () -> any SMBTransport)? = nil
    ) {
        self.sourceID = sourceID
        self.host = host
        self.port = port
        self.sharePath = Self.normalizeShareName(sharePath)
        self.username = username
        self.password = password
        self.transportFactory = transportFactory

        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("primuse_smb_cache")
            .appendingPathComponent(sourceID)
            .appendingPathComponent(MusicSourceSecurityRevision.cacheNamespace(for: sourceID))
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        self.cacheDirectory = cacheDir
    }

    func connect() async throws {
        try await runWithRetry("connect", at: sharePath.isEmpty ? nil : "/" + sharePath) {
            let client = try self.ensureServerConnection()
            if self.sharePath.isEmpty == false {
                let normalizedShare = try Self.validatedShareName(self.sharePath)
                _ = try await Self.awaitRequest { _ in
                    try await client.connectShare(normalizedShare)
                }
            } else {
                _ = try await self.rawListShares()
            }
        }
    }

    func disconnect() async {
        metadataIdleTask?.cancel()
        metadataIdleTask = nil
        metadataLaneDisabled = false
        metadataLaneHasSucceeded = false

        let fg = client
        let bg = backgroundClient
        let meta = metadataClient
        client = nil
        backgroundClient = nil
        metadataClient = nil

        if let fg { await fg.disconnect() }
        if let bg { await bg.disconnect() }
        if let meta { await meta.disconnect() }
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
                    let client = try self.ensureServerConnection()
                    let normalizedShare = try Self.validatedShareName(shareName)
                    return try await Self.awaitRequest(stallTimeout: RemoteRequestDeadline.listingStallTimeout) { _ in
                        let items = try await client.listDirectory(share: normalizedShare, path: relativePath)
                        return items
                            .filter { Self.isUserVisibleEntry($0.name) }
                            .map { item -> RemoteFileItem in
                                let size = item.isDirectory ? 0 : item.size
                                let modified = item.modificationDate
                                return RemoteFileItem(
                                    name: item.name,
                                    path: Self.appendPathComponent(item.name, to: normalizedPath),
                                    isDirectory: item.isDirectory,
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
        guard case let .share(shareName, relativePath) = try resolve(path: normalizedPath) else {
            throw SourceError.connectionFailed("SMB share not selected")
        }

        let localURL = cacheDirectory.appendingPathComponent(Self.cacheFileName(for: normalizedPath))
        if FileManager.default.fileExists(atPath: localURL.path) {
            return localURL
        }

        let tempURL = cacheDirectory.appendingPathComponent(
            "\(Self.cacheFileName(for: normalizedPath)).part-\(UUID().uuidString)"
        )
        do {
            try await runWithRetry("download", at: normalizedPath) {
                let client = try self.ensureServerConnection()
                let normalizedShare = try Self.validatedShareName(shareName)
                try await Self.awaitRequest { activity in
                    try await client.downloadFile(share: normalizedShare, path: relativePath, to: tempURL) { _, _ in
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

    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        try await fetchRange(path: path, offset: offset, length: length, priority: .userInitiated)
    }

    func fetchRange(
        path: String,
        offset: Int64,
        length: Int64,
        priority: RangeFetchPriority
    ) async throws -> Data {
        guard length > 0 else { return Data() }
        let normalizedPath = Self.normalizeRemotePath(path)
        guard case let .share(shareName, relativePath) = try resolve(path: normalizedPath) else {
            throw SourceError.connectionFailed("SMB share not selected")
        }

        switch priority {
        case .userInitiated:
            return try await runWithRetry("read", at: normalizedPath) {
                let client = try self.ensureServerConnection()
                let normalizedShare = try Self.validatedShareName(shareName)
                return try await Self.readRange(
                    client: client,
                    share: normalizedShare,
                    relativePath: relativePath,
                    offset: offset,
                    length: length
                )
            }
        case .background:
            return try await runBackgroundWithRetry("read", at: normalizedPath) {
                let client = try self.ensureBackgroundServerConnection()
                let normalizedShare = try Self.validatedShareName(shareName)
                return try await Self.readRange(
                    client: client,
                    share: normalizedShare,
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
        guard !metadataLaneDisabled else {
            return try await fetchRange(path: path, offset: offset, length: length, priority: .background)
        }

        lastMetadataReadAt = Date()
        scheduleMetadataIdleClose()
        do {
            let data = try await retrying(.metadata, "read", normalizedPath) {
                let client = try self.ensureMetadataServerConnection()
                let normalizedShare = try Self.validatedShareName(shareName)
                return try await Self.readRange(
                    client: client,
                    share: normalizedShare,
                    relativePath: relativePath,
                    offset: offset,
                    length: length
                )
            }
            metadataLaneHasSucceeded = true
            return data
        } catch {
            if OperationCancellationPolicy.isCancellation(error) { throw error }
            if let sourceError = error as? SourceError {
                switch sourceError {
                case .fileNotFound, .pathNotFound: throw error
                default: break
                }
            }
            guard !metadataLaneHasSucceeded else { throw error }
            metadataLaneDisabled = true
            let ns = error as NSError
            plog("⚠️ SMB metadata lane disabled after \(ns.domain)(\(ns.code))")
            return try await fetchRange(path: path, offset: offset, length: length, priority: .background)
        }
    }

    private func scheduleMetadataIdleClose() {
        guard metadataIdleTask == nil else { return }
        metadataIdleTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.metadataIdleTimeout))
                guard let self else { return }
                if await self.closeIdleMetadataLane() { return }
            }
        }
    }

    private func closeIdleMetadataLane() async -> Bool {
        guard let lastMetadataReadAt,
              Date().timeIntervalSince(lastMetadataReadAt) >= Self.metadataIdleTimeout - 1 else {
            return false
        }
        metadataIdleTask = nil
        await invalidateMetadataConnection()
        return true
    }

    private static func readRange(
        client: SMBClient,
        share: String,
        relativePath: String,
        offset: Int64,
        length: Int64
    ) async throws -> Data {
        if offset < 0 {
            let attrs = try await awaitRequest { _ in
                try await client.attributesOfItem(share: share, path: relativePath)
            }
            let total = attrs.size
            let start = max(0, total + offset)
            guard let requestedEnd = SafeByteRange.exclusiveEnd(offset: start, length: length) else {
                return Data()
            }
            let end = min(total, requestedEnd)
            guard start < end else { return Data() }
            return try await readContents(
                client: client,
                share: share,
                relativePath: relativePath,
                range: UInt64(start)..<UInt64(end)
            )
        }
        guard let end = SafeByteRange.exclusiveEnd(offset: offset, length: length) else {
            return Data()
        }
        return try await readContents(
            client: client,
            share: share,
            relativePath: relativePath,
            range: UInt64(offset)..<UInt64(end)
        )
    }

    private static func readContents(
        client: SMBClient,
        share: String,
        relativePath: String,
        range: Range<UInt64>
    ) async throws -> Data {
        try await awaitRequest { activity in
            try await client.readFile(
                share: share,
                path: relativePath,
                range: range,
                progress: { _ in activity.noteProgress() }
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
                        let data = try autoreleasepool { try handle.read(upToCount: chunkSize) } ?? Data()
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
        guard case let .share(shareName, relativePath) = try resolve(path: normalizedPath) else {
            throw SourceError.connectionFailed("SMB share not selected")
        }

        let performWrite: @Sendable (SMBClient) async throws -> Void = { client in
            let normalizedShare = try Self.validatedShareName(shareName)
            do {
                try await Self.awaitRequest { activity in
                    try await client.writeFile(
                        share: normalizedShare,
                        path: relativePath,
                        data: data,
                        createIntermediateDirectories: true,
                        atomic: false
                    ) { _ in
                        activity.noteProgress()
                    }
                }
            } catch {
                throw MetadataWriteFailurePolicy.denial(error) ?? error
            }
        }

        switch priority {
        case .userInitiated:
            try await runWithRetry("write", at: normalizedPath) {
                let client = try self.ensureServerConnection()
                try await performWrite(client)
            }
        case .background:
            try await runBackgroundWithRetry("write", at: normalizedPath) {
                let client = try self.ensureBackgroundServerConnection()
                try await performWrite(client)
            }
        }
    }

    func moveFileWithoutReplacing(
        from: String,
        to: String,
        expected: EmbeddedMetadataRemoteFileState
    ) async throws {
        guard (from as NSString).deletingLastPathComponent == (to as NSString).deletingLastPathComponent,
              case let .share(share, sourcePath) = try resolve(path: Self.normalizeRemotePath(from)),
              case let .share(destinationShare, destinationPath) = try resolve(path: Self.normalizeRemotePath(to)),
              share == destinationShare else {
            throw SongFileRenameError.unsupported
        }
        let client = try ensureServerConnection()
        let normalizedShare = try Self.validatedShareName(share)
        let attrs = try await Self.awaitRequest { _ in
            try await client.attributesOfItem(share: normalizedShare, path: sourcePath)
        }
        let current = EmbeddedMetadataRemoteFileState(
            fileSize: attrs.size,
            modifiedDate: attrs.modificationDate,
            revision: Self.fileRevision(size: attrs.size, modifiedDate: attrs.modificationDate)
        )
        guard expected.matches(current) else {
            throw EmbeddedMetadataWritebackSourceError.conflict
        }
        try await Self.awaitRequest { _ in
            try await client.moveItem(share: normalizedShare, from: sourcePath, to: destinationPath, overwrite: false)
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
        let client = try ensureServerConnection()
        let normalizedShare = try Self.validatedShareName(share)
        if (try? await Self.awaitRequest({ _ in
            try await client.attributesOfItem(share: normalizedShare, path: destinationPath)
        })) != nil {
            throw SourceFolderMutationError.destinationExists
        }
        try await Self.awaitRequest { _ in
            try await client.moveItem(share: normalizedShare, from: sourcePath, to: destinationPath, overwrite: false)
        }
    }

    func moveItem(at path: String, to newPath: String, isDirectory: Bool) async throws {
        guard case let .share(share, sourcePath) = try resolve(path: Self.normalizeRemotePath(path)),
              case let .share(destinationShare, destinationPath) = try resolve(path: Self.normalizeRemotePath(newPath)),
              share == destinationShare, sourcePath != "/", destinationPath != "/" else {
            throw SourceFolderMutationError.unsupported
        }
        let client = try ensureServerConnection()
        let normalizedShare = try Self.validatedShareName(share)
        if (try? await Self.awaitRequest({ _ in
            try await client.attributesOfItem(share: normalizedShare, path: destinationPath)
        })) != nil {
            throw SourceFolderMutationError.destinationExists
        }
        try await Self.awaitRequest { _ in
            try await client.moveItem(share: normalizedShare, from: sourcePath, to: destinationPath, overwrite: false)
        }
    }

    func copyFileWithoutReplacing(at path: String, to newPath: String) async throws {
        guard case let .share(share, from) = try resolve(path: Self.normalizeRemotePath(path)),
              case let .share(toShare, to) = try resolve(path: Self.normalizeRemotePath(newPath)),
              share == toShare, from != "/", to != "/" else {
            throw SourceFolderMutationError.unsupported
        }
        let client = try ensureServerConnection()
        let normalizedShare = try Self.validatedShareName(share)
        if (try? await Self.awaitRequest({ _ in
            try await client.attributesOfItem(share: normalizedShare, path: to)
        })) != nil {
            throw SourceFolderMutationError.destinationExists
        }
        let staging = ((to as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent(".primuse-copy-" + UUID().uuidString)
        do {
            try await Self.awaitRequest { _ in
                try await client.copyItem(share: normalizedShare, from: from, to: staging, overwrite: false)
            }
            try await Self.awaitRequest { _ in
                try await client.moveItem(share: normalizedShare, from: staging, to: to, overwrite: false)
            }
        } catch {
            try? await Self.awaitRequest { _ in
                try await client.removeItem(share: normalizedShare, path: staging, recursive: false)
            }
            throw error
        }
    }

    func deleteDirectory(at path: String) async throws {
        let normalizedPath = Self.normalizeRemotePath(path)
        guard case let .share(shareName, relativePath) = try resolve(path: normalizedPath),
              relativePath != "/" else {
            throw SourceFolderMutationError.unsupported
        }
        try await runWithRetry("delete", at: normalizedPath) {
            let client = try self.ensureServerConnection()
            let normalizedShare = try Self.validatedShareName(shareName)
            do {
                try await Self.awaitRequest { _ in
                    try await client.removeItem(share: normalizedShare, path: relativePath, recursive: true)
                }
            } catch {
                throw Self.mapDeleteMutationError(error, path: normalizedPath)
            }
        }
    }

    func metadataWritebackState(for path: String) async throws -> EmbeddedMetadataRemoteFileState {
        let normalizedPath = Self.normalizeRemotePath(path)
        guard case let .share(shareName, relativePath) = try resolve(path: normalizedPath) else {
            throw SourceError.connectionFailed("SMB share not selected")
        }
        return try await runWithRetry("attributes", at: normalizedPath) {
            let client = try self.ensureServerConnection()
            let normalizedShare = try Self.validatedShareName(shareName)
            let attrs = try await Self.awaitRequest { _ in
                try await client.attributesOfItem(share: normalizedShare, path: relativePath)
            }
            return EmbeddedMetadataRemoteFileState(
                fileSize: attrs.size,
                modifiedDate: attrs.modificationDate,
                revision: Self.fileRevision(size: attrs.size, modifiedDate: attrs.modificationDate)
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
        let client = try ensureServerConnection()
        let normalizedShare = try Self.validatedShareName(shareName)
        let directory = (relativePath as NSString).deletingLastPathComponent
        let fileName = (relativePath as NSString).lastPathComponent
        let nonce = UUID().uuidString
        let stagingName = ".\(fileName).primuse-writeback-\(nonce)"
        let backupName = ".\(fileName).primuse-backup-\(nonce)"
        let baseDir = directory.isEmpty ? "/" : directory
        let stagingPath = (baseDir as NSString).appendingPathComponent(stagingName)
        let backupPath = (baseDir as NSString).appendingPathComponent(backupName)

        var originalMoved = false
        do {
            try await Self.awaitRequest { activity in
                try await client.uploadFile(
                    from: localURL,
                    share: normalizedShare,
                    path: stagingPath,
                    overwrite: true
                ) { _, _ in
                    activity.noteProgress()
                }
            }
            let attrs = try await Self.awaitRequest { _ in
                try await client.attributesOfItem(share: normalizedShare, path: relativePath)
            }
            let current = EmbeddedMetadataRemoteFileState(
                fileSize: attrs.size,
                modifiedDate: attrs.modificationDate,
                revision: Self.fileRevision(size: attrs.size, modifiedDate: attrs.modificationDate)
            )
            guard expected.matches(current) else {
                throw EmbeddedMetadataWritebackSourceError.conflict
            }

            try await Self.awaitRequest { _ in
                try await client.moveItem(share: normalizedShare, from: relativePath, to: backupPath, overwrite: false)
            }
            originalMoved = true
            do {
                try await Self.awaitRequest { _ in
                    try await client.moveItem(share: normalizedShare, from: stagingPath, to: relativePath, overwrite: false)
                }
                originalMoved = false
            } catch {
                do {
                    try await Self.awaitRequest { _ in
                        try await client.moveItem(share: normalizedShare, from: backupPath, to: relativePath, overwrite: false)
                    }
                    originalMoved = false
                } catch let restoreError {
                    throw SourceError.connectionFailed(
                        "SMB publish failed and the original remains at \(backupPath): \(restoreError.localizedDescription)"
                    )
                }
                throw error
            }
            do {
                try await Self.awaitRequest { _ in
                    try await client.removeItem(share: normalizedShare, path: backupPath, recursive: false)
                }
            } catch {
                plog("⚠️ SMB metadata writeback left recovery backup at \(backupPath): \(error.localizedDescription)")
            }
        } catch {
            if !originalMoved {
                try? await Self.awaitRequest { _ in
                    try await client.removeItem(share: normalizedShare, path: stagingPath, recursive: false)
                }
            }
            throw error
        }
    }

    func invalidateMetadataWritebackCache(for path: String) async {
        let normalizedPath = Self.normalizeRemotePath(path)
        try? FileManager.default.removeItem(
            at: cacheDirectory.appendingPathComponent(Self.cacheFileName(for: normalizedPath))
        )
    }

    func deleteFile(at path: String) async throws {
        let normalizedPath = Self.normalizeRemotePath(path)
        guard case let .share(shareName, relativePath) = try resolve(path: normalizedPath) else {
            throw SourceError.connectionFailed("SMB share not selected")
        }

        try await runWithRetry("delete", at: normalizedPath) {
            let client = try self.ensureServerConnection()
            let normalizedShare = try Self.validatedShareName(shareName)
            do {
                try await Self.awaitRequest { _ in
                    try await client.removeItem(share: normalizedShare, path: relativePath, recursive: false)
                }
            } catch {
                throw Self.mapDeleteMutationError(error, path: normalizedPath)
            }
        }
    }

    private static func mapDeleteMutationError(_ error: Error, path: String) -> Error {
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain {
            switch ns.code {
            case Int(ENOENT): return SourceError.fileNotFound(path)
            case Int(EACCES), Int(EPERM): return SourceFileMutationError.permissionDenied
            case Int(EROFS): return SourceFileMutationError.readOnly
            default: break
            }
        }
        return error
    }

    private nonisolated static func fileRevision(size: Int64, modifiedDate: Date?) -> String? {
        guard let modifiedDate else { return nil }
        return "smb:\(size):\(Int64(modifiedDate.timeIntervalSince1970 * 1_000))"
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
            } else if let scannable = SidecarHintResolver.scannableItem(item, index: sidecarIndex) {
                continuation.yield(scannable)
            }
        }
    }

    private func ensureServerConnection() throws -> SMBClient {
        if let client { return client }
        let created = try makeClient(lane: "foreground")
        client = created
        return created
    }

    private func ensureBackgroundServerConnection() throws -> SMBClient {
        if let backgroundClient { return backgroundClient }
        let created = try makeClient(lane: "background")
        backgroundClient = created
        return created
    }

    private func ensureMetadataServerConnection() throws -> SMBClient {
        if let metadataClient { return metadataClient }
        let created = try makeClient(lane: "metadata")
        metadataClient = created
        return created
    }

    private func makeClient(lane: String) throws -> SMBClient {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let serverURL = try Self.buildSMBUrl(host: trimmedHost, port: port)
        plog("ℹ️ SMB \(lane) connecting to \(serverURL.absoluteString) (original host: \(trimmedHost))")

        let cleanUser = NetworkCredentialPolicy.username(username)
        let cleanPassword = NetworkCredentialPolicy.password(password)
        if cleanUser.count != username.count {
            plog("⚠️ SMB username trimmed surrounding whitespace: \(username.count)→\(cleanUser.count)")
        }

        let resolvedHost = serverURL.host ?? trimmedHost
        let resolvedPort = UInt16(clamping: serverURL.port ?? port)
        let config = SMBClientConfiguration(
            host: resolvedHost,
            port: resolvedPort,
            credential: SMBCredential(username: cleanUser, password: cleanPassword)
        )
        return SMBClient(configuration: config, transportFactory: transportFactory)
    }

    private static func validatedShareName(_ shareName: String) throws -> String {
        let normalized = normalizeShareName(shareName)
        guard !normalized.isEmpty else {
            throw SourceError.connectionFailed("SMB share not selected")
        }
        return normalized
    }

    private func rawListShares() async throws -> [(name: String, comment: String)] {
        try Task.checkCancellation()
        let client = try ensureServerConnection()
        do {
            let shares = try await Self.awaitRequest { _ in
                try await client.listShares(includeHidden: true)
            }
            try Task.checkCancellation()
            let visible = shares.filter { Self.isUserVisibleShare($0.name) }.count
            plog("✅ SMB foreground listShares succeeded host=\(host):\(port) total=\(shares.count) visible=\(visible)")
            return shares.map { (name: $0.name, comment: $0.comment) }
        } catch {
            if !OperationCancellationPolicy.isCancellation(error) {
                plog("⚠️ SMB foreground listShares failed host=\(host):\(port) error=\(SMBURLPolicy.errorSummary(error))")
            }
            await invalidateConnection()
            throw error
        }
    }

    private func invalidateConnection() async {
        let current = client
        client = nil
        if let current { await current.disconnect() }
    }

    private func invalidateBackgroundConnection() async {
        let current = backgroundClient
        backgroundClient = nil
        if let current { await current.disconnect() }
    }

    private func invalidateMetadataConnection() async {
        let current = metadataClient
        metadataClient = nil
        if let current { await current.disconnect() }
    }

    private func invalidate(_ lane: RetryLane) async {
        switch lane {
        case .foreground: await invalidateConnection()
        case .background: await invalidateBackgroundConnection()
        case .metadata: await invalidateMetadataConnection()
        }
    }

    private func mayReconnect(_ lane: RetryLane) -> Bool {
        lane == .metadata ? !metadataLaneDisabled : true
    }

    private static func awaitRequest<T: Sendable>(
        stallTimeout: TimeInterval = RemoteRequestDeadline.standardStallTimeout,
        _ operation: @escaping @Sendable (RemoteRequestDeadline.Activity) async throws -> T
    ) async throws -> T {
        try await RemoteRequestDeadline.run(stallTimeout: stallTimeout, operation: operation)
    }

    private func runWithRetry<T: Sendable>(
        _ operation: String, at location: String? = nil, _ block: () async throws -> T
    ) async throws -> T {
        try await retrying(.foreground, operation, location, block)
    }

    private func runBackgroundWithRetry<T: Sendable>(
        _ operation: String, at location: String? = nil, _ block: () async throws -> T
    ) async throws -> T {
        try await retrying(.background, operation, location, block)
    }

    private func retrying<T: Sendable>(
        _ lane: RetryLane, _ operation: String, _ location: String?, _ block: () async throws -> T
    ) async throws -> T {
        let place = location ?? ""
        let keysByLocation = operation != "read" && operation != "write"
        var firstWasEmptyReply: Bool?
        while true {
            do {
                try Task.checkCancellation()
                let value = try await block()
                if firstWasEmptyReply != nil, keysByLocation {
                    failureLedger.forget(operation: operation, location: place)
                }
                lastCompletedOperation[lane.rawValue] = operation
                return value
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let ns = error as NSError
                guard let firstEmpty = firstWasEmptyReply else {
                    switch SMBLocationFailurePolicy.firstFailure(
                        errorDomain: ns.domain,
                        errorCode: ns.code,
                        coolingDown: keysByLocation && failureLedger.isCoolingDown(operation: operation, location: place)
                    ) {
                    case .reconnectAndRetry where mayReconnect(lane):
                        firstWasEmptyReply = SMBLocationFailurePolicy.isEmptyReply(
                            errorDomain: ns.domain,
                            errorCode: ns.code
                        )
                        plog("⚠️ SMB \(lane.rawValue) recoverable error \(ns.domain)(\(ns.code)), reconnecting: "
                             + ns.localizedDescription + logLabel(operation, place)
                             + " after=\(lastCompletedOperation[lane.rawValue] ?? "-")")
                        await invalidate(lane)
                        continue
                    case .failUnreadable:
                        throw RemoteLocationUnreadableError(path: place, operation: operation)
                    case .reconnectAndRetry, .fail:
                        throw Self.mapSMBError(error, listingPath: operation == "list" ? place : nil)
                    }
                }
                let outcome = SMBLocationFailurePolicy.retryFailure(
                    errorDomain: ns.domain,
                    errorCode: ns.code,
                    firstWasEmptyReply: firstEmpty
                )
                plog("⚠️ SMB \(lane.rawValue) retry failed \(ns.domain)(\(ns.code))" + logLabel(operation, place)
                     + (outcome.invalidatesConnection ? "" : ", session kept"))
                if outcome.recordsCooldown, keysByLocation {
                    failureLedger.recordUnreadable(operation: operation, location: place)
                }
                if outcome.invalidatesConnection { await invalidate(lane) }
                if outcome.isUnreadableLocation, keysByLocation {
                    throw RemoteLocationUnreadableError(path: place, operation: operation)
                }
                throw Self.mapSMBError(error, listingPath: operation == "list" ? place : nil)
            }
        }
    }

    private func logLabel(_ operation: String, _ location: String) -> String {
        guard !location.isEmpty else { return " [\(operation)]" }
        let key = SMBLocationCooldownLedger.key(operation: operation, location: location)
        guard loggedLocationKeys.count < 512, loggedLocationKeys.insert(key).inserted else {
            return " [\(operation) id=\(RemoteLocationFingerprint.key(location))]"
        }
        return " [\(operation) \(RemoteLocationFingerprint.describe(location))]"
    }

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

    nonisolated static func buildSMBUrl(host: String, port: Int) throws -> URL {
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

    private nonisolated static func forwardResolveIPv4(_ hostname: String) -> String? {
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

    private nonisolated static func reverseResolve(ipv6 address: String) -> String? {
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
