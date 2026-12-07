import CryptoKit
import Foundation
import PrimuseKit

/// 列目录回 401:单独的错误,列目录的重试循环据此判断要不要再试(`WebDAVDirectoryRejectionPolicy`),别处照旧当认证失败。
private struct WebDAVDirectoryUnauthorized: Error {}

actor WebDAVSource: MusicSourceConnector, OpenListSTRMResolvingConnector, PathFileRenameConnector,
    DestructiveDirectoryListingConfirmingConnector,
    EmbeddedMetadataWritebackAdapter {
    nonisolated let supportsSidecarWriting = true
    nonisolated let directoryListingConcurrency = 8
    let sourceID: String
    private let host: String
    private let port: Int?
    private let useSsl: Bool
    private let basePath: String?
    private let username: String
    private let password: String
    private let alternateTLSValidationHostname: String?
    private let mutationSession: URLSession?
    private let sessionConfiguration: @Sendable () -> URLSessionConfiguration
    private let quotaRegistry: RequestQuotaRegistry
    private let directoryTiming: RequestExecutor.Timing
    private var isConnected = false
    private var verifiedRouteGeneration: UInt64?
    private var connectionGeneration = UUID()
    /// 哪一次连接已经用这套账号密码成功列过目录(那之后列目录的 401 先当成服务器一时拒绝,见 `WebDAVDirectoryRejectionPolicy`)。
    private var directoryCredentialsAccepted: UUID?
    /// 服务器无故回过 401 之后,列目录一次只发一个;nil = 照常并发。
    private var directoryListingTurns: WebDAVDirectoryListingTurns?
    private var connectTask: Task<Void, Error>?
    private var didLogWholeResourceMetadataFallback = false
    private var didLogFirstRangeRequest = false
    /// 给整库读取的日志限幅 —— 细节见 DiagnosticLogSampler。
    private var metadataStatusLogSampler = DiagnosticLogSampler(detailLimit: 20)
    private var metadataRedirectLogSampler = DiagnosticLogSampler(detailLimit: 10)
    private var metadataSuccessLogSampler = DiagnosticLogSampler(detailLimit: 3)
    private static let diagnosticBodyByteLimit = 4096
    private var metadataSuffixRangeCapabilityCache = MetadataSuffixRangeCapabilityCache()
    private var completeMetadataFallbackTasks: [String: Task<URL, Error>] = [:]
    /// The server (or a reverse proxy in front of it) answered a byte-range
    /// read with the whole file. Playback ranges are then cut from one local
    /// copy instead of failing, or re-downloading the file, chunk by chunk.
    private var rangeRequestsUnsupported = false
    private let cacheDirectory: URL

    /// 长生命周期 session, 让 fetchRange 复用 HTTP keep-alive 连接,
    /// 避免每次 chunk fetch 都重新 SSL handshake。
    /// 8 路并发: 配合 CloudPlaybackSource 小文件全 prefetch 时多 chunk 并发。
    private var directorySession: URLSession?
    private var activeDirectoryTasks: [UUID: Task<(Data, URLResponse), Error>] = [:]
    private var rangeSession: URLSession?
    private var redirectedMediaSession: URLSession?

    init(
        sourceID: String,
        host: String,
        port: Int? = nil,
        useSsl: Bool,
        basePath: String? = nil,
        username: String,
        password: String,
        alternateTLSValidationHostname: String? = nil,
        mutationSession: URLSession? = nil,
        sessionConfiguration: @escaping @Sendable () -> URLSessionConfiguration = { .default },
        quotaRegistry: RequestQuotaRegistry = .shared,
        directoryTiming: RequestExecutor.Timing = .init()
    ) {
        self.sourceID = sourceID
        self.mutationSession = mutationSession
        self.sessionConfiguration = sessionConfiguration
        self.quotaRegistry = quotaRegistry
        self.directoryTiming = directoryTiming
        self.host = host
        self.port = port
        self.useSsl = useSsl
        self.basePath = basePath
        self.username = username
        self.password = password
        self.alternateTLSValidationHostname = alternateTLSValidationHostname

        // Per-source cache dir avoids file-name collisions when two WebDAV sources
        // happen to expose files with the same relative path.
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("primuse_webdav_cache")
            .appendingPathComponent(sourceID)
            .appendingPathComponent(MusicSourceSecurityRevision.cacheNamespace(for: sourceID))
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        self.cacheDirectory = cacheDir
        self.directorySession = Self.makeRangeSession(
            host: host, port: port, useSsl: useSsl, username: username, password: password,
            alternateTLSValidationHostname: alternateTLSValidationHostname, configuration: sessionConfiguration()
        )
        self.rangeSession = Self.makeRangeSession(
            host: host, port: port, useSsl: useSsl, username: username, password: password,
            alternateTLSValidationHostname: alternateTLSValidationHostname, configuration: sessionConfiguration()
        )
        self.redirectedMediaSession = Self.makeRangeSession(
            host: host, port: port, useSsl: useSsl,
            username: username, password: password,
            alternateTLSValidationHostname: alternateTLSValidationHostname,
            configuration: sessionConfiguration(), manualMediaRedirects: true
        )
    }

    private static func makeRangeSession(
        host: String,
        port: Int?,
        useSsl: Bool,
        username: String,
        password: String,
        alternateTLSValidationHostname: String?,
        configuration config: URLSessionConfiguration,
        manualMediaRedirects: Bool = false
    ) -> URLSession {
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 600
        config.httpMaximumConnectionsPerHost = 8
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let trust = SmartSSLDelegate(
            httpUsername: username,
            httpPassword: password,
            httpCredentialEndpoint: NetworkEndpointIdentity(
                scheme: useSsl ? "https" : "http",
                host: host,
                port: port
            ),
            redirectPolicy: .sameEndpoint,
            alternateServerTrustHostname: alternateTLSValidationHostname,
            alternateServerTrustEndpoint: NetworkEndpointIdentity(
                scheme: useSsl ? "https" : "http",
                host: host,
                port: port
            )
        )
        if manualMediaRedirects {
            return TrustedHTTPTransport.makeMediaSession(configuration: config, trust: trust)
        }
        return URLSession(configuration: config, delegate: trust, delegateQueue: nil)
    }

    func connect() async throws {
        try Task.checkCancellation()
        ensureTransportSessions()
        let generation = connectionGeneration
        if let connectTask {
            try await connectTask.value
            guard connectionGeneration == generation else { throw CancellationError() }
            return
        }
        let routeGeneration = await SourceConnectionRuntime.shared.routeGeneration()
        if isConnected, !SourceSessionRouteValidation.needsRevalidation(
            verifiedGeneration: verifiedRouteGeneration,
            currentGeneration: routeGeneration
        ) { return }
        let task = Task { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.establishConnection(generation: generation, routeGeneration: routeGeneration)
        }
        connectTask = task
        defer {
            if connectionGeneration == generation { connectTask = nil }
        }
        try await task.value
        guard connectionGeneration == generation else { throw CancellationError() }
    }

    private func establishConnection(generation: UUID, routeGeneration: UInt64) async throws {
        guard connectionGeneration == generation else { throw CancellationError() }
        // All WebDAV transports use per-connector sessions.
        do {
            _ = try await listFilesUsingTrustedTransport(at: "/")
            try Task.checkCancellation()
            guard connectionGeneration == generation else { throw CancellationError() }
            isConnected = true
            verifiedRouteGeneration = routeGeneration
        } catch {
            guard connectionGeneration == generation else { throw CancellationError() }
            if useSsl, SSLTrustStore.sslErrorDomain(from: error) != nil {
                resetDirectorySession()
            }
            throw error
        }
    }

    func disconnect() async {
        connectionGeneration = UUID()
        isConnected = false
        verifiedRouteGeneration = nil
        await directoryListingTurns?.cancelAll()
        directoryListingTurns = nil
        connectTask?.cancel()
        connectTask = nil
        completeMetadataFallbackTasks.values.forEach { $0.cancel() }
        completeMetadataFallbackTasks.removeAll()
        directorySession?.invalidateAndCancel()
        directorySession = nil
        for task in activeDirectoryTasks.values { task.cancel() }
        activeDirectoryTasks.removeAll()
        rangeSession?.invalidateAndCancel()
        rangeSession = nil
        redirectedMediaSession?.invalidateAndCancel()
        redirectedMediaSession = nil
    }

    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        guard isConnected else {
            throw SourceError.connectionFailed("Not connected")
        }

        let generation = connectionGeneration
        var completedRetryAttempts = 0
        var completedRateLimitWaits = 0
        var completedRejectionRetries = 0
        while true {
            try Task.checkCancellation()
            guard connectionGeneration == generation else { throw CancellationError() }
            do {
                let turns = directoryListingTurns
                try await turns?.acquire()
                defer { if let turns { Task { await turns.release() } } }
                return try await listFilesUsingTrustedTransport(at: path, completedRateLimitWaits: completedRateLimitWaits, separatesUnauthorized: true)
            } catch {
                guard connectionGeneration == generation else { throw CancellationError() }
                if OperationCancellationPolicy.isCancellation(error) {
                    throw CancellationError()
                }

                // 这个连接用同一套账号密码列过别的目录,这一个却回 401:多半是同时列时服务器一时拒绝。改成一次列一个、隔一会儿再试。
                if error is WebDAVDirectoryUnauthorized {
                    guard let delay = WebDAVDirectoryRejectionPolicy.retryDelay(credentialsAcceptedOnThisConnection: directoryCredentialsAccepted == generation, completedRetries: completedRejectionRetries) else { throw SourceError.authenticationFailed }
                    completedRejectionRetries += 1
                    if directoryListingTurns == nil {
                        directoryListingTurns = WebDAVDirectoryListingTurns()
                        plog("⚠️ WebDAV answered 401 to a directory listing after this connection had listed with the same credentials; listing one directory at a time and retrying")
                    }
                    try await directoryTiming.sleep(delay)
                    continue
                }

                // 限流不是连接坏了: 不断开重连, 按服务端的节奏等一等再列同一个目录。
                // 等完还被限流就原样抛出, ConnectorScanner 据此停下这一轮扫描。
                if let status = error as? RemoteDirectoryHTTPStatusError, status.isRateLimited {
                    guard let delay = RemoteDirectoryRateLimitPolicy.delay(
                        completedWaits: completedRateLimitWaits,
                        retryAfter: status.retryAfter
                    ) else { throw status }
                    completedRateLimitWaits += 1
                    plog("⏳ WebDAV directory listing rate limited (HTTP \(status.statusCode)); retrying \(path) in \(Int(delay))s")
                    try await directoryTiming.sleep(delay)
                    continue
                }

                let outcome: RemoteDirectoryListingOutcome = RemoteDirectoryTransportErrorPolicy
                    .isRetryable(error) ? .retryableFailure : .permanentFailure
                switch RemoteDirectoryRecoveryPolicy.decision(
                    outcome: outcome,
                    completedRetryAttempts: completedRetryAttempts,
                    emptyNeedsFreshConfirmation: false
                ) {
                case .retryFreshConnection:
                    completedRetryAttempts += 1
                    resetDirectorySession()
                case .accept:
                    assertionFailure("A directory error cannot be accepted")
                    throw error
                case .fail:
                    if outcome == .retryableFailure {
                        resetDirectorySession()
                    }
                    if let status = error as? RemoteDirectoryHTTPStatusError {
                        throw SourceError.connectionFailed(status.localizedDescription)
                    }
                    throw error
                }
            }
        }
    }

    func listFiles(
        at path: String,
        confirmingPreviouslyObservedPaths paths: Set<String>
    ) async throws -> [RemoteFileItem] {
        let generation = connectionGeneration
        let first = try await listFiles(at: path)
        try Task.checkCancellation()
        guard connectionGeneration == generation else { throw CancellationError() }
        let firstMissing = WebDAVDirectoryListingConfirmationPolicy.missingPaths(
            previouslyObserved: paths,
            listed: Set(first.map(\.path))
        )
        guard !firstMissing.isEmpty else { return first }

        // A fresh transport prevents one truncated keep-alive response from
        // becoming an authoritative deletion. Real removals are accepted when
        // both independent directory snapshots omit the same paths.
        resetDirectorySession()
        let second = try await listFilesUsingTrustedTransport(at: path)
        try Task.checkCancellation()
        let secondMissing = WebDAVDirectoryListingConfirmationPolicy.missingPaths(
            previouslyObserved: paths,
            listed: Set(second.map(\.path))
        )
        guard WebDAVDirectoryListingConfirmationPolicy.acceptsIndependentConfirmation(
            firstMissing: firstMissing,
            secondMissing: secondMissing
        ) else {
            throw SourceError.connectionFailed(
                "WebDAV directory changed while confirming removed files"
            )
        }
        return second
    }

    private func requireTransportSession(_ session: URLSession?) throws -> URLSession {
        try Task.checkCancellation()
        // Disconnect can run while a read awaits a redirect or retry. Late
        // requests must stop instead of unwrapping a cleared session.
        guard let session else { throw CancellationError() }
        return session
    }

    private func ensureTransportSessions() {
        if directorySession == nil {
            directorySession = Self.makeRangeSession(
                host: host,
                port: port,
                useSsl: useSsl,
                username: username,
                password: password,
                alternateTLSValidationHostname: alternateTLSValidationHostname,
                configuration: sessionConfiguration()
            )
        }
        if rangeSession == nil {
            rangeSession = Self.makeRangeSession(
                host: host,
                port: port,
                useSsl: useSsl,
                username: username,
                password: password,
                alternateTLSValidationHostname: alternateTLSValidationHostname,
                configuration: sessionConfiguration()
            )
        }
        if redirectedMediaSession == nil {
            redirectedMediaSession = Self.makeRangeSession(
                host: host, port: port, useSsl: useSsl,
                username: username, password: password,
                alternateTLSValidationHostname: alternateTLSValidationHostname,
                configuration: sessionConfiguration(), manualMediaRedirects: true
            )
        }
    }

    private func resetDirectorySession() {
        guard directorySession != nil else { return }
        // Other directories may still own requests on this session. They finish
        // normally; disconnect() cancels their individually tracked tasks.
        directorySession?.finishTasksAndInvalidate()
        directorySession = Self.makeRangeSession(
            host: host,
            port: port,
            useSsl: useSsl,
            username: username,
            password: password,
            alternateTLSValidationHostname: alternateTLSValidationHostname,
            configuration: sessionConfiguration()
        )
    }

    private static func cacheFileName(for path: String) -> String {
        CacheFileNamePolicy.make(path: path)
    }

    func localURL(for path: String) async throws -> URL {
        guard isConnected else {
            throw SourceError.connectionFailed("Not connected")
        }
        let generation = connectionGeneration

        // 缓存名用 SHA256 哈希: 朴素的 '/' → '_' 替换会让 "/A/B.mp3" 与 "/A_B.mp3"
        // 撞到同一缓存键、播到错误文件。
        let baseName = Self.cacheFileName(for: path)
        let localPath = cacheDirectory.appendingPathComponent(baseName)

        if FileManager.default.fileExists(atPath: localPath.path) {
            return localPath
        }

        // Publish only complete downloads so cancellation cannot leave a partial
        // file that subsequent reads mistake for a complete cache hit.
        let tempPath = cacheDirectory.appendingPathComponent(
            "\(baseName).part-\(UUID().uuidString)"
        )

        do {
            let request = try makeWebDAVRequest(url: fileURL(for: path), method: "GET")
            let (downloadedURL, response) = try await downloadFollowingMediaRedirects(for: request)
            defer { try? FileManager.default.removeItem(at: downloadedURL) }
            try Task.checkCancellation()
            guard connectionGeneration == generation else { throw CancellationError() }
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                if let status = (response as? HTTPURLResponse)?.statusCode,
                   status == 401 || status == 403 {
                    throw SourceError.authenticationFailed
                }
                throw SourceError.connectionFailed(
                    "WebDAV download failed: HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)"
                )
            }
            try FileManager.default.moveItem(at: downloadedURL, to: tempPath)
            if FileManager.default.fileExists(atPath: localPath.path) {
                try? FileManager.default.removeItem(at: tempPath)
            } else {
                try FileManager.default.moveItem(at: tempPath, to: localPath)
            }
        } catch {
            try? FileManager.default.removeItem(at: tempPath)
            throw error
        }
        return localPath
    }

    func deleteFile(at path: String) async throws {
        let session = try requireTransportSession(rangeSession)
        let request = try makeWebDAVRequest(url: fileURL(for: path), method: "DELETE")
        // Use one response contract for HTTP and HTTPS. The provider callback
        // otherwise treats accepted/incomplete 202 and 207 replies as success.
        let (_, response) = try await TrustedHTTPTransport.data(for: request, session: mutationSession ?? session)
        guard let http = response as? HTTPURLResponse else {
            throw SourceError.connectionFailed("Invalid WebDAV delete response")
        }
        switch http.statusCode {
        case 200, 204: break
        case 401: throw SourceError.authenticationFailed
        case 403: throw SourceFileMutationError.permissionDenied
        case 404, 410: throw SourceError.fileNotFound(path)
        case 405: throw SourceFileMutationError.readOnly
        default:
            throw RemoteMediaHTTPError(service: "WebDAV", statusCode: http.statusCode)
        }
        invalidateLocalCache(for: path)
    }

    func writeFile(data: Data, to path: String) async throws {
        let current = try await resourceMetadata(at: path)
        var request = try makeWebDAVRequest(url: fileURL(for: path), method: "PUT")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        if let current {
            guard let etag = WebDAVWritebackPolicy.strongETag(current.etag) else {
                throw EmbeddedMetadataWritebackSourceError.missingStrongRevision
            }
            request.setValue(etag, forHTTPHeaderField: "If-Match")
        } else {
            request.setValue("*", forHTTPHeaderField: "If-None-Match")
        }

        let response = try await send(data: data, for: request)
        try validateMutationResponse(response, operation: "PUT")

        guard let written = try await resourceMetadata(at: path),
              let writtenETag = WebDAVWritebackPolicy.strongETag(written.etag) else {
            throw EmbeddedMetadataWritebackSourceError.missingStrongRevision
        }
        let fetched = try await fetchWholeResource(
            at: path,
            expectedETag: writtenETag,
            maximumBytes: max(PlainHTTPClient.defaultMaxBytes, data.count + 64 * 1024)
        )
        guard Self.sha256(fetched) == Self.sha256(data) else {
            throw EmbeddedMetadataWritebackSourceError.remoteVerificationFailed
        }
        invalidateLocalCache(for: path)
    }

    func canMutateDirectories() async -> Bool { true }

    func renameDirectory(at path: String, to newPath: String) async throws {
        guard (path as NSString).deletingLastPathComponent == (newPath as NSString).deletingLastPathComponent,
              !sourceRelativePath(path).isEmpty else {
            throw SourceFolderMutationError.unsupported
        }
        var request = try makeWebDAVRequest(url: collectionURL(for: path), method: "MOVE")
        request.setValue(try collectionURL(for: newPath).absoluteString, forHTTPHeaderField: "Destination")
        request.setValue("F", forHTTPHeaderField: "Overwrite")
        let (_, response) = try await TrustedHTTPTransport.data(
            for: request, session: try requireTransportSession(mutationSession ?? rangeSession), maxBytes: 1024 * 1024)
        if (response as? HTTPURLResponse)?.statusCode == 412 {
            throw SourceFolderMutationError.destinationExists
        }
        try validateMutationResponse(response, operation: "MOVE")
    }

    func deleteDirectory(at path: String) async throws {
        guard !sourceRelativePath(path).isEmpty else { throw SourceFolderMutationError.unsupported }
        let request = try makeWebDAVRequest(url: collectionURL(for: path), method: "DELETE")
        let (_, response) = try await TrustedHTTPTransport.data(
            for: request, session: try requireTransportSession(mutationSession ?? rangeSession), maxBytes: 1024 * 1024)
        guard let http = response as? HTTPURLResponse else {
            throw SourceError.connectionFailed("Invalid WebDAV delete response")
        }
        switch http.statusCode {
        // 207 是多状态:目录里有一部分没删掉。
        case 207: throw SourceFolderMutationError.partiallyDeleted
        case 200, 202, 204: break
        case 401: throw SourceError.authenticationFailed
        case 403: throw SourceFileMutationError.permissionDenied
        case 404, 410: throw SourceError.fileNotFound(path)
        case 405: throw SourceFileMutationError.readOnly
        case 423: throw EmbeddedMetadataWritebackSourceError.conflict
        default: throw RemoteMediaHTTPError(service: "WebDAV", statusCode: http.statusCode)
        }
    }

    func moveItem(at path: String, to newPath: String, isDirectory: Bool) async throws {
        try await transferItem(at: path, to: newPath, isDirectory: isDirectory, method: "MOVE")
        if !isDirectory { invalidateLocalCache(for: path) }
    }

    func copyFileWithoutReplacing(at path: String, to newPath: String) async throws {
        try await transferItem(at: path, to: newPath, isDirectory: false, method: "COPY")
    }

    private func transferItem(at path: String, to newPath: String, isDirectory: Bool, method: String) async throws {
        guard !sourceRelativePath(path).isEmpty, !sourceRelativePath(newPath).isEmpty else {
            throw SourceFolderMutationError.unsupported
        }
        let source = isDirectory ? try collectionURL(for: path) : try fileURL(for: path)
        let destination = isDirectory ? try collectionURL(for: newPath) : try fileURL(for: newPath)
        var request = try makeWebDAVRequest(url: source, method: method)
        request.setValue(destination.absoluteString, forHTTPHeaderField: "Destination")
        request.setValue("F", forHTTPHeaderField: "Overwrite")
        let (_, response) = try await TrustedHTTPTransport.data(
            for: request, session: try requireTransportSession(mutationSession ?? rangeSession), maxBytes: 1024 * 1024)
        if (response as? HTTPURLResponse)?.statusCode == 412 {
            throw SourceFolderMutationError.destinationExists
        }
        try validateMutationResponse(response, operation: method)
    }

    /// 目录的地址带结尾的 `/`:有的服务器对不带斜杠的集合回 301,而 MOVE、DELETE 不跟随跳转。
    private func collectionURL(for path: String) throws -> URL {
        var url = try serverURL()
        let components = sourceRelativePath(path).split(separator: "/")
        for (index, component) in components.enumerated() {
            url.appendPathComponent(String(component), isDirectory: index == components.count - 1)
        }
        return url
    }

    func moveFileWithoutReplacing(from: String, to: String, expected: EmbeddedMetadataRemoteFileState) async throws {
        guard (from as NSString).deletingLastPathComponent == (to as NSString).deletingLastPathComponent,
              let etag = WebDAVWritebackPolicy.strongETag(expected.revision) else {
            throw EmbeddedMetadataWritebackSourceError.missingStrongRevision
        }
        var request = try makeWebDAVRequest(url: fileURL(for: from), method: "MOVE")
        request.setValue(try fileURL(for: to).absoluteString, forHTTPHeaderField: "Destination")
        request.setValue("F", forHTTPHeaderField: "Overwrite")
        request.setValue(etag, forHTTPHeaderField: "If-Match")
        let (_, response) = try await TrustedHTTPTransport.data(
            for: request, session: try requireTransportSession(mutationSession ?? rangeSession), maxBytes: 1024 * 1024)
        try validateMutationResponse(response, operation: "MOVE")
        invalidateLocalCache(for: from)
        invalidateLocalCache(for: to)
    }

    func metadataWritebackState(for path: String) async throws -> EmbeddedMetadataRemoteFileState {
        guard let metadata = try await resourceMetadata(at: path),
              let eTag = WebDAVWritebackPolicy.strongETag(metadata.etag),
              let size = metadata.contentLength,
              size >= 0 else {
            throw EmbeddedMetadataWritebackSourceError.missingStrongRevision
        }
        return EmbeddedMetadataRemoteFileState(
            fileSize: size,
            modifiedDate: WebDAVMultistatusParser.lastModifiedDate(metadata.lastModified),
            revision: eTag
        )
    }

    func replaceMetadataFile(
        at path: String,
        with localURL: URL,
        expected: EmbeddedMetadataRemoteFileState
    ) async throws {
        guard let originalETag = WebDAVWritebackPolicy.strongETag(expected.revision) else {
            throw EmbeddedMetadataWritebackSourceError.missingStrongRevision
        }
        let temporaryPath = Self.temporaryWritebackPath(for: path)
        do {
            var put = try makeWebDAVRequest(url: fileURL(for: temporaryPath), method: "PUT")
            put.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            put.setValue("*", forHTTPHeaderField: "If-None-Match")
            let putResponse = try await send(fileAt: localURL, for: put)
            try validateMutationResponse(putResponse, operation: "PUT")

            let destinationURL = try fileURL(for: path)
            var move = try makeWebDAVRequest(url: fileURL(for: temporaryPath), method: "MOVE")
            move.setValue(destinationURL.absoluteString, forHTTPHeaderField: "Destination")
            move.setValue("T", forHTTPHeaderField: "Overwrite")
            guard let destinationCondition = WebDAVWritebackPolicy.taggedDestinationCondition(
                destinationURL: destinationURL,
                strongETag: originalETag
            ) else {
                throw EmbeddedMetadataWritebackSourceError.missingStrongRevision
            }
            move.setValue(destinationCondition, forHTTPHeaderField: "If")
            let (_, moveResponse) = try await TrustedHTTPTransport.data(
                for: move,
                session: try requireTransportSession(rangeSession),
                maxBytes: 1024 * 1024
            )
            if (moveResponse as? HTTPURLResponse)?.statusCode == 412 {
                // 有的服务器（群晖这类前面隔着反向代理的）不按我们写的地址形式匹配 `If` 里的目标，
                // 每次带条件的覆盖都回 412，重扫也没用。重新读一次目标：仍是下载、编辑的那一份
                // （强 ETag 一致）才去掉条件覆盖一次；真被改过照旧当冲突。
                let current = try await metadataWritebackState(for: path)
                guard expected.matches(current) else {
                    plog("⚠️ WebDAV writeback conflict stage=move status=412 destinationChanged=true path=\(path)")
                    throw EmbeddedMetadataWritebackSourceError.conflict
                }
                plog("⚠️ WebDAV conditional MOVE answered 412 although the destination is unchanged; replacing without the If condition path=\(path)")
                move.setValue(nil, forHTTPHeaderField: "If")
                let (_, retryResponse) = try await TrustedHTTPTransport.data(
                    for: move,
                    session: try requireTransportSession(rangeSession),
                    maxBytes: 1024 * 1024
                )
                try validateMutationResponse(retryResponse, operation: "MOVE")
            } else {
                try validateMutationResponse(moveResponse, operation: "MOVE")
            }
        } catch {
            try? await deleteFile(at: temporaryPath)
            throw error
        }
        invalidateLocalCache(for: path)
    }

    func invalidateMetadataWritebackCache(for path: String) async {
        invalidateLocalCache(for: path)
    }

    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        let localURL = try await localURL(for: path)
        return AsyncThrowingStream { continuation in
            let producer = Task {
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
                    Task.isCancelled ? continuation.finish() : continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in producer.cancel() }
        }
    }

    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        guard let rangeHeader = SafeByteRange.httpHeader(offset: offset, length: length) else {
            return Data()
        }
        if rangeRequestsUnsupported {
            // A queue seed may read an existing local copy but must not turn
            // into a complete download.
            if SpeculativeRangeRead.isActive,
               !FileManager.default.fileExists(
                   atPath: cacheDirectory.appendingPathComponent(Self.cacheFileName(for: path)).path
               ) {
                throw SpeculativeRangeReadError.rangeUnsupported
            }
            return try await rangeFromCompleteFile(path: path, offset: offset, length: length)
        }
        let request = try makeRangeRequest(path: path, rangeHeader: rangeHeader)
        let maxBytes = Int(clamping: max(length, 0))
        let responseLimit = maxBytes > Int.max - 64 * 1024 ? Int.max : maxBytes + 64 * 1024
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await dataFollowingMediaRedirects(
                for: request,
                maxBytes: max(PlainHTTPClient.defaultMaxBytes, responseLimit)
            )
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum
            && length <= 8 * 1_024 * 1_024 {
            // Only a whole-file answer overruns a window this far below the
            // response limit.
            noteRangeRequestsUnsupported(path: path)
            if SpeculativeRangeRead.isActive { throw SpeculativeRangeReadError.rangeUnsupported }
            return try await rangeFromCompleteFile(path: path, offset: offset, length: length)
        }
        if let http = response as? HTTPURLResponse, http.statusCode == 200,
           !HTTPByteRangeResponsePolicy.acceptsWholeResourceResponse(
               bodyLength: data.count,
               requestedOffset: offset,
               requestedLength: length
           ) {
            try rejectNonMediaResponseIfNeeded(http, data: data, path: path)
            noteRangeRequestsUnsupported(path: path)
            // The body in hand is the complete file: keep it rather than
            // fetching it again for the next chunk.
            try storeCompleteFile(data, for: path)
            return try await rangeFromCompleteFile(path: path, offset: offset, length: length)
        }
        return try validateStrictRangeResponse(
            response,
            data: data,
            path: path,
            offset: offset,
            length: length
        )
    }

    private func noteRangeRequestsUnsupported(path: String) {
        guard !rangeRequestsUnsupported else { return }
        rangeRequestsUnsupported = true
        plog("⚠️ WebDAV server ignored Range source=\(sourceID.prefix(8)) path=\(path); serving playback from complete downloads")
    }

    private func storeCompleteFile(_ data: Data, for path: String) throws {
        let localPath = cacheDirectory.appendingPathComponent(Self.cacheFileName(for: path))
        guard !FileManager.default.fileExists(atPath: localPath.path) else { return }
        let tempPath = cacheDirectory.appendingPathComponent(
            "\(Self.cacheFileName(for: path)).part-\(UUID().uuidString)"
        )
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        do {
            try data.write(to: tempPath, options: .atomic)
            if FileManager.default.fileExists(atPath: localPath.path) {
                try? FileManager.default.removeItem(at: tempPath)
            } else {
                try FileManager.default.moveItem(at: tempPath, to: localPath)
            }
        } catch {
            try? FileManager.default.removeItem(at: tempPath)
            throw error
        }
    }

    /// One byte window out of the complete local copy (`localURL` downloads
    /// it once and keeps it).
    private func rangeFromCompleteFile(path: String, offset: Int64, length: Int64) async throws -> Data {
        let file = try await localURL(for: path)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let fileSize = Int64((try file.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0)
        let start: Int64
        if offset < 0 {
            start = max(0, fileSize + offset)
        } else {
            guard SafeByteRange.exclusiveEnd(offset: offset, length: length) != nil else { return Data() }
            start = offset
        }
        guard start < fileSize else { return Data() }
        try handle.seek(toOffset: UInt64(start))
        return try handle.read(upToCount: Int(clamping: min(length, fileSize - start))) ?? Data()
    }

    func fetchMetadataRange(
        path: String,
        offset: Int64,
        length: Int64,
        intent: MetadataRangeReadIntent
    ) async throws -> Data {
        guard let rangeHeader = SafeByteRange.httpHeader(offset: offset, length: length) else {
            return Data()
        }
        let request = try makeRangeRequest(path: path, rangeHeader: rangeHeader)
        let startedAt = Date()
        let data = try await fetchMetadataRange(
            request: request,
            mediaPath: path,
            offset: offset,
            length: length,
            intent: intent
        )
        logMetadataReadSuccess(
            url: request.url,
            rangeHeader: rangeHeader,
            byteCount: data.count,
            path: path,
            startedAt: startedAt
        )
        return data
    }

    /// 只记前几条成功的读取。整批失败的日志里最难回答的问题是"这个源到底
    /// 有没有成功过一次" —— 有这几行才有对照, 没有就说明一首都没读下来。
    private func logMetadataReadSuccess(
        url: URL?,
        rangeHeader: String,
        byteCount: Int,
        path: String,
        startedAt: Date
    ) {
        let endpoint = metadataEndpointKey(for: url) ?? "?"
        let decision = metadataSuccessLogSampler.record(key: "ok#\(endpoint)")
        guard decision.detailed else { return }
        plog(String(
            format: "🌐 WebDAV metadata ok endpoint=%@ elapsed=%.2fs range=%@ bytes=%d path=%@",
            endpoint,
            Date().timeIntervalSince(startedAt),
            rangeHeader,
            byteCount,
            path
        ))
    }

    private func fetchMetadataRange(
        request: URLRequest,
        mediaPath path: String,
        offset: Int64,
        length: Int64,
        intent: MetadataRangeReadIntent
    ) async throws -> Data {
        let requestStartedAt = Date()
        if offset < 0 {
            return try await fetchMetadataSuffix(
                request: request,
                mediaPath: path,
                offset: offset,
                length: length,
                intent: intent
            )
        }
        // 离开头超过 16 MB 的读取(几 GB 的 mdat 之后的 moov 等): 服务器不认 Range 回 200 时,
        // 得先流过整段前缀才拿得到这几个字节。端点已知不认 Range 就不再发请求。
        let consumesPrefix = WholeResourceMetadataRangePolicy.consumesWholeResponsePrefix(
            requestedOffset: offset,
            requestedLength: length
        )
        if !consumesPrefix {
            if intent == .explicitSingleFileCompleteFallback,
               let cachedURL = cachedCompleteMetadataFallbackURL(for: path) {
                return try boundedMetadataSlice(cachedURL, offset: offset, length: length)
            }
            if metadataSuffixRangeIsKnownUnsupported(for: request.url) {
                return try await farMetadataRangeWithoutRangeSupport(
                    request: request,
                    mediaPath: path,
                    offset: offset,
                    length: length,
                    intent: intent
                )
            }
        }
        if let url = request.url, TrustedHTTPTransport.requiresPlainSocket(for: url) {
            let requestedBodyBytes = Int(clamping: max(length, 0))
            let maximumRangedBodyBytes = requestedBodyBytes > Int.max - 64 * 1024
                ? Int.max
                : requestedBodyBytes + 64 * 1024
            let wholeResponsePrefixLimit = WholeResourceMetadataRangePolicy
                .wholeResponsePrefixLimit(
                    requestedOffset: offset,
                    requestedLength: length
                )
            let (temporaryURL, response) = try await TrustedHTTPTransport.download(
                for: request,
                session: try requireTransportSession(rangeSession),
                maximumRangedBodyBytes: maximumRangedBodyBytes,
                wholeResponsePrefixLimit: wholeResponsePrefixLimit
            )
            defer { try? FileManager.default.removeItem(at: temporaryURL) }
            guard let http = response as? HTTPURLResponse else {
                throw SourceError.connectionFailed("Invalid WebDAV metadata response")
            }
            let bodyLength = try temporaryResponseBodyLength(at: temporaryURL)
            let responsePrefix = try boundedMetadataSlice(
                temporaryURL,
                offset: 0,
                length: min(bodyLength, 4 * 1024)
            )
            switch http.statusCode {
            case 206:
                try rejectNonMediaResponseIfNeeded(http, data: responsePrefix, path: path)
                guard HTTPByteRangeResponsePolicy.validatedTotalLength(
                    contentRange: http.value(forHTTPHeaderField: "Content-Range"),
                    contentLength: http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init),
                    bodyLength: Int(clamping: bodyLength),
                    requestedOffset: offset,
                    requestedLength: length
                ) != nil else {
                    throw MetadataRangeReadError.invalidRangeResponse
                }
                return try boundedMetadataSlice(temporaryURL, offset: 0, length: length)
            case 200:
                guard consumesPrefix else {
                    // 前缀限额是 0, 响应体没读。
                    rememberUnsupportedMetadataSuffixRange(
                        requestedURL: request.url,
                        responseURL: response.url
                    )
                    return try await farMetadataRangeWithoutRangeSupport(
                        request: request,
                        mediaPath: path,
                        offset: offset,
                        length: length,
                        intent: intent
                    )
                }
                try rejectNonMediaResponseIfNeeded(http, data: responsePrefix, path: path)
                let slice = try boundedMetadataSlice(temporaryURL, offset: offset, length: length)
                if !didLogWholeResourceMetadataFallback {
                    didLogWholeResourceMetadataFallback = true
                    plog("WebDAV metadata fallback: public HTTP server ignored Range; using a disk-backed metadata slice")
                }
                return slice
            default:
                throw metadataStatusError(
                    http,
                    path: path,
                    request: request,
                    bodyPrefix: responsePrefix,
                    startedAt: requestStartedAt
                )
            }
        }
        let (bytes, response) = try await bytesFollowingMediaRedirects(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw SourceError.connectionFailed("Invalid WebDAV metadata response")
        }
        switch http.statusCode {
        case 206:
            var data = Data()
            data.reserveCapacity(Int(clamping: length))
            for try await byte in bytes {
                data.append(byte)
                if data.count > Int(clamping: length) { break }
            }
            try rejectNonMediaResponseIfNeeded(http, data: data, path: path)
            guard HTTPByteRangeResponsePolicy.validatedTotalLength(
                contentRange: http.value(forHTTPHeaderField: "Content-Range"),
                contentLength: http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init),
                bodyLength: data.count,
                requestedOffset: offset,
                requestedLength: length
            ) != nil else {
                throw MetadataRangeReadError.invalidRangeResponse
            }
            return data
        case 200:
            guard consumesPrefix else {
                // 一个字节都不读, 断开这次传输。
                bytes.task.cancel()
                rememberUnsupportedMetadataSuffixRange(
                    requestedURL: request.url,
                    responseURL: response.url
                )
                return try await farMetadataRangeWithoutRangeSupport(
                    request: request,
                    mediaPath: path,
                    offset: offset,
                    length: length,
                    intent: intent
                )
            }
            let data = try await boundedMetadataSlice(
                bytes,
                offset: offset,
                length: length
            )
            try rejectNonMediaResponseIfNeeded(http, data: data, path: path)
            if !didLogWholeResourceMetadataFallback {
                didLogWholeResourceMetadataFallback = true
                plog("WebDAV metadata fallback: server ignored Range; streaming a bounded metadata slice without relaxing playback validation")
            }
            return data
        default:
            throw metadataStatusError(
                http,
                path: path,
                request: request,
                bodyPrefix: await errorBodyPrefix(bytes),
                startedAt: requestStartedAt
            )
        }
    }

    private func fetchMetadataSuffix(
        request: URLRequest,
        mediaPath path: String,
        offset: Int64,
        length: Int64,
        intent: MetadataRangeReadIntent
    ) async throws -> Data {
        let requestStartedAt = Date()
        if let cachedURL = cachedCompleteMetadataFallbackURL(for: path),
           intent == .explicitSingleFileCompleteFallback {
            return try boundedMetadataSlice(cachedURL, offset: offset, length: length)
        }

        if metadataSuffixRangeIsKnownUnsupported(for: request.url) {
            switch intent {
            case .bulkBounded:
                throw MetadataRangeReadError.suffixRangeUnsupported
            case .explicitSingleFileCompleteFallback:
                let completeURL = try await completeMetadataFallbackURL(
                    request: request,
                    mediaPath: path
                )
                return try boundedMetadataSlice(completeURL, offset: offset, length: length)
            }
        }

        let requestedBodyBytes = Int(clamping: max(length, 0))
        let maximumRangedBodyBytes = requestedBodyBytes > Int.max - 64 * 1024
            ? Int.max
            : requestedBodyBytes + 64 * 1024
        let (temporaryURL, response) = try await downloadFollowingMediaRedirects(
            for: request,
            maximumBytes: maximumRangedBodyBytes,
            wholeResponsePrefixLimit: 0
        )
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        guard let http = response as? HTTPURLResponse else {
            throw SourceError.connectionFailed("Invalid WebDAV metadata response")
        }
        switch http.statusCode {
        case 206:
            let bodyLength = try temporaryResponseBodyLength(at: temporaryURL)
            let responsePrefix = try boundedMetadataSlice(
                temporaryURL,
                offset: 0,
                length: min(bodyLength, 4 * 1024)
            )
            try rejectNonMediaResponseIfNeeded(http, data: responsePrefix, path: path)
            guard HTTPByteRangeResponsePolicy.validatedTotalLength(
                contentRange: http.value(forHTTPHeaderField: "Content-Range"),
                contentLength: http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init),
                bodyLength: Int(clamping: bodyLength),
                requestedOffset: offset,
                requestedLength: length
            ) != nil else {
                throw MetadataRangeReadError.invalidRangeResponse
            }
            return try boundedMetadataSlice(temporaryURL, offset: 0, length: length)
        case 200:
            rememberUnsupportedMetadataSuffixRange(
                requestedURL: request.url,
                responseURL: response.url
            )
            switch WholeResourceMetadataRangePolicy.responseDisposition(
                requestedOffset: offset,
                intent: intent
            ) {
            case .consumeBoundedPrefix:
                assertionFailure("A suffix request cannot consume a response prefix")
                throw MetadataRangeReadError.suffixRangeUnsupported
            case .rejectSuffixWithoutConsuming:
                throw MetadataRangeReadError.suffixRangeUnsupported
            case .useCompleteFileFallback:
                let completeURL = try await completeMetadataFallbackURL(
                    request: request,
                    mediaPath: path
                )
                return try boundedMetadataSlice(completeURL, offset: offset, length: length)
            }
        default:
            throw metadataStatusError(
                http,
                path: path,
                request: request,
                bodyPrefix: try? boundedMetadataSlice(
                    temporaryURL,
                    offset: 0,
                    length: Int64(Self.diagnosticBodyByteLimit)
                ),
                startedAt: requestStartedAt
            )
        }
    }

    /// 离开头太远、而端点不认 Range: 批量读取直接拒绝(跟尾部读取一样); 用户点的单曲重读
    /// 整首下载一次, 和尾部读取共用那份缓存。
    private func farMetadataRangeWithoutRangeSupport(
        request: URLRequest,
        mediaPath path: String,
        offset: Int64,
        length: Int64,
        intent: MetadataRangeReadIntent
    ) async throws -> Data {
        switch intent {
        case .bulkBounded:
            throw MetadataRangeReadError.suffixRangeUnsupported
        case .explicitSingleFileCompleteFallback:
            let completeURL = try await completeMetadataFallbackURL(
                request: request,
                mediaPath: path
            )
            return try boundedMetadataSlice(completeURL, offset: offset, length: length)
        }
    }

    private func metadataSuffixRangeIsKnownUnsupported(for url: URL?) -> Bool {
        metadataSuffixRangeCapabilityCache.isUnsupported(
            endpointKey: metadataEndpointKey(for: url)
        )
    }

    private func rememberUnsupportedMetadataSuffixRange(
        requestedURL: URL?,
        responseURL: URL?
    ) {
        metadataSuffixRangeCapabilityCache.recordUnsupported(
            requestedEndpointKey: metadataEndpointKey(for: requestedURL),
            finalEndpointKey: metadataEndpointKey(for: responseURL)
        )
        if !didLogWholeResourceMetadataFallback {
            didLogWholeResourceMetadataFallback = true
            plog("WebDAV metadata fallback: endpoint ignored a suffix Range; bulk reads will stop before consuming the response body")
        }
    }

    private func metadataEndpointKey(for url: URL?) -> String? {
        guard let url, let endpoint = NetworkEndpointIdentity(url: url) else { return nil }
        return endpoint.key
    }

    /// 带上真正回这个状态的主机。挂载代理(alist/OpenList 之类)自己报的 5xx 和
    /// 跟随 302 之后由对象存储报的 5xx, 原本在界面上分不出来 —— 而这两端要查的
    /// 东西完全不同。
    private func metadataStatusError(
        _ response: HTTPURLResponse,
        path: String,
        request: URLRequest?,
        bodyPrefix: Data?,
        startedAt: Date? = nil
    ) -> RemoteMetadataHTTPStatusError {
        let responseEndpoint = response.url.flatMap { NetworkEndpointIdentity(url: $0) }
        let sourceEndpoint = (try? serverURL()).flatMap { NetworkEndpointIdentity(url: $0) }
        let error = RemoteMetadataHTTPStatusError(
            service: "WebDAV",
            statusCode: response.statusCode,
            origin: Self.originDescription(for: response.url),
            followedRedirect: responseEndpoint != nil
                && sourceEndpoint != nil
                && responseEndpoint != sourceEndpoint
        )
        logMetadataStatusFailure(
            response,
            error: error,
            path: path,
            request: request,
            bodyPrefix: bodyPrefix,
            startedAt: startedAt
        )
        return error
    }

    /// 导出的日志要能直接回答"这个状态码是谁回的、它说了什么"。挂载代理会把
    /// 后端的真实原因写在响应体里(alist 之类回的是一小段 JSON), 而那段 body
    /// 原本是被直接丢掉的 —— 界面上只剩一个光秃秃的状态码。
    private func logMetadataStatusFailure(
        _ response: HTTPURLResponse,
        error: RemoteMetadataHTTPStatusError,
        path: String,
        request: URLRequest?,
        bodyPrefix: Data?,
        startedAt: Date?
    ) {
        let origin = error.origin ?? "?"
        let decision = metadataStatusLogSampler.record(
            key: "status#\(origin)#\(response.statusCode)"
        )
        guard decision.detailed else {
            if decision.summarize {
                plog("🌐 WebDAV metadata HTTP \(response.statusCode) origin=\(origin) x\(decision.count) (details suppressed)")
            }
            return
        }
        var fields = [
            "🌐 WebDAV metadata HTTP \(response.statusCode)",
            "origin=\(origin)",
            "redirected=\(error.followedRedirect ? "yes" : "no")",
        ]
        if let startedAt {
            fields.append(String(format: "elapsed=%.2fs", Date().timeIntervalSince(startedAt)))
        }
        if let range = request?.value(forHTTPHeaderField: "Range") {
            fields.append("range=\(range)")
        }
        fields.append("path=\(path)")
        for header in ["Content-Type", "Content-Length", "Content-Range", "Server", "Retry-After"] {
            guard let value = response.value(forHTTPHeaderField: header) else { continue }
            fields.append("\(header.lowercased())=\(value)")
        }
        if let location = response.value(forHTTPHeaderField: "Location") {
            let destination = URL(string: location, relativeTo: response.url)?.absoluteURL
            fields.append("location=\(Self.redactedURLDescription(destination))")
        }
        if let bodyPrefix, !bodyPrefix.isEmpty {
            fields.append("body=\(Self.printableBodyPrefix(bodyPrefix))")
        }
        plog(fields.joined(separator: " "))
    }

    /// 302 到对象存储/CDN 是这条链路最容易出问题的一跳: 之后的失败由另一台
    /// 机器给出, 而原先的日志里连"跳过这一跳"这件事都看不到。
    private func logMediaRedirect(
        from request: URLRequest,
        response: HTTPURLResponse,
        redirected: URLRequest?
    ) {
        guard (300...399).contains(response.statusCode) else { return }
        let destination = response.value(forHTTPHeaderField: "Location")
            .flatMap { URL(string: $0, relativeTo: response.url ?? request.url)?.absoluteURL }
        let destinationKey = destination.flatMap { NetworkEndpointIdentity(url: $0)?.key } ?? "?"
        let decision = metadataRedirectLogSampler.record(key: "redirect#\(destinationKey)")
        guard decision.detailed else {
            if decision.summarize {
                plog("🌐 WebDAV redirect \(response.statusCode) → \(destinationKey) x\(decision.count) (details suppressed)")
            }
            return
        }
        var line = "🌐 WebDAV redirect \(response.statusCode)"
        line += " from=\(Self.originDescription(for: request.url) ?? "?")"
        line += " to=\(Self.redactedURLDescription(destination))"
        if let followed = redirected?.url {
            line += " followed=yes"
            let requestedScheme = destination?.scheme?.lowercased()
            let followedScheme = followed.scheme?.lowercased()
            if let requestedScheme, let followedScheme, requestedScheme != followedScheme {
                line += " scheme=\(requestedScheme)→\(followedScheme)"
            }
        } else {
            line += " followed=no (redirect policy rejected it)"
        }
        plog(line)
    }

    /// 错误响应体一般只有几百字节。读一小段留给日志, 读失败就算了 —— 诊断
    /// 信息不值得盖过真正的错误。
    private func errorBodyPrefix(_ bytes: URLSession.AsyncBytes) async -> Data {
        var prefix = Data()
        prefix.reserveCapacity(Self.diagnosticBodyByteLimit)
        do {
            for try await byte in bytes {
                prefix.append(byte)
                if prefix.count >= Self.diagnosticBodyByteLimit { break }
            }
        } catch {
            // 读不到就少一条线索, 不改变结论。
        }
        return prefix
    }

    /// 错误响应体往往是一小段 JSON 或一整页 HTML。折成一行、截断, 并且不让
    /// 二进制内容进日志。
    private static func printableBodyPrefix(_ data: Data, limit: Int = 400) -> String {
        guard !data.prefix(64).contains(0) else { return "<binary \(data.count) bytes>" }
        let text = String(decoding: data.prefix(limit * 4), as: UTF8.self)
        let collapsed = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return "<empty>" }
        return collapsed.count > limit ? String(collapsed.prefix(limit)) + "…" : collapsed
    }

    /// 重定向目标常常是一条带签名的临时直链。日志要的是"去了哪台机器、哪条
    /// 路径", 签名和令牌不必跟着进日志。
    private static func redactedURLDescription(_ url: URL?) -> String {
        guard let url else { return "?" }
        var description = ""
        if let scheme = url.scheme { description += "\(scheme)://" }
        description += originDescription(for: url) ?? "?"
        description += url.path
        if let query = url.query, !query.isEmpty {
            description += "?<\(query.split(separator: "&").count) params redacted>"
        }
        return description
    }

    /// host[:端口], 默认端口省掉 —— 这行是给人看的, 不参与任何判断。
    private static func originDescription(for url: URL?) -> String? {
        guard let url, let host = url.host, !host.isEmpty else { return nil }
        let scheme = url.scheme?.lowercased() ?? "http"
        guard let port = url.port,
              port != NetworkEndpointIdentity.defaultPort(for: scheme) else {
            return host
        }
        return "\(host):\(port)"
    }

    private func cachedCompleteMetadataFallbackURL(for path: String) -> URL? {
        let url = completeMetadataFallbackCacheURL(for: path)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    private func completeMetadataFallbackCacheURL(for path: String) -> URL {
        // Reuse the connector's canonical complete-file cache. An explicit
        // reread may follow a suffix probe with `localURL(for:)`; sharing the
        // destination guarantees that path does not download the same file a
        // second time during the complete metadata parse.
        cacheDirectory.appendingPathComponent(Self.cacheFileName(for: path))
    }

    private func completeMetadataFallbackURL(
        request: URLRequest,
        mediaPath path: String
    ) async throws -> URL {
        if let cachedURL = cachedCompleteMetadataFallbackURL(for: path) {
            return cachedURL
        }
        if let task = completeMetadataFallbackTasks[path] {
            return try await awaitCompleteMetadataFallbackTask(task)
        }

        var completeRequest = request
        completeRequest.setValue(nil, forHTTPHeaderField: "Range")
        let task = Task { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.downloadCompleteMetadataFallback(
                request: completeRequest,
                mediaPath: path
            )
        }
        completeMetadataFallbackTasks[path] = task
        do {
            let url = try await awaitCompleteMetadataFallbackTask(task)
            completeMetadataFallbackTasks.removeValue(forKey: path)
            return url
        } catch {
            completeMetadataFallbackTasks.removeValue(forKey: path)
            throw error
        }
    }

    private func awaitCompleteMetadataFallbackTask(
        _ task: Task<URL, Error>
    ) async throws -> URL {
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func downloadCompleteMetadataFallback(
        request: URLRequest,
        mediaPath path: String
    ) async throws -> URL {
        let (downloadedURL, response) = try await downloadFollowingMediaRedirects(for: request)
        var shouldRemoveDownload = true
        defer {
            if shouldRemoveDownload {
                try? FileManager.default.removeItem(at: downloadedURL)
            }
        }
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 200 else {
            if let status = (response as? HTTPURLResponse)?.statusCode,
               status == 401 || status == 403 {
                throw SourceError.authenticationFailed
            }
            throw SourceError.connectionFailed(
                "WebDAV complete metadata fallback failed: HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)"
            )
        }
        let bodyLength = try temporaryResponseBodyLength(at: downloadedURL)
        let responsePrefix = try boundedMetadataSlice(
            downloadedURL,
            offset: 0,
            length: min(bodyLength, 4 * 1024)
        )
        try rejectNonMediaResponseIfNeeded(http, data: responsePrefix, path: path)

        let cacheURL = completeMetadataFallbackCacheURL(for: path)
        if FileManager.default.fileExists(atPath: cacheURL.path) {
            return cacheURL
        }
        do {
            try FileManager.default.moveItem(at: downloadedURL, to: cacheURL)
            shouldRemoveDownload = false
            return cacheURL
        } catch {
            if FileManager.default.fileExists(atPath: cacheURL.path) {
                return cacheURL
            }
            throw error
        }
    }

    private func mediaResponseFollowingRedirects<Payload: Sendable>(
        for request: URLRequest,
        load: @Sendable (URLRequest, URLSession) async throws -> (Payload, URLResponse),
        discard: @Sendable (Payload) -> Void
    ) async throws -> (Payload, URLResponse) {
        let generation = connectionGeneration
        return try await TrustedHTTPTransport.mediaResponseFollowingRedirects(
            for: request,
            session: try requireTransportSession(redirectedMediaSession),
            validate: { try await self.checkMediaGeneration(generation) },
            redirectRequest: { await self.redirectedMediaRequest(from: $0, response: $1) },
            load: load, discard: discard
        )
    }

    private func checkMediaGeneration(_ generation: UUID) throws {
        try Task.checkCancellation()
        guard connectionGeneration == generation else { throw CancellationError() }
    }

    private func dataFollowingMediaRedirects(
        for request: URLRequest,
        maxBytes: Int
    ) async throws -> (Data, URLResponse) {
        try await mediaResponseFollowingRedirects(
            for: request,
            load: { request, session in
                try await TrustedHTTPTransport.dataWithoutRedirects(
                    for: request, session: session, maxBytes: maxBytes
                )
            },
            discard: { _ in }
        )
    }

    private func downloadFollowingMediaRedirects(
        for request: URLRequest,
        maximumBytes: Int? = nil,
        wholeResponsePrefixLimit: Int? = nil
    ) async throws -> (URL, URLResponse) {
        try await mediaResponseFollowingRedirects(
            for: request,
            load: { request, session in
                try await TrustedHTTPTransport.downloadWithoutRedirects(
                    for: request, session: session,
                    maximumRangedBodyBytes: maximumBytes,
                    wholeResponsePrefixLimit: wholeResponsePrefixLimit
                )
            },
            discard: { try? FileManager.default.removeItem(at: $0) }
        )
    }

    private func bytesFollowingMediaRedirects(
        for request: URLRequest
    ) async throws -> (URLSession.AsyncBytes, URLResponse) {
        try await mediaResponseFollowingRedirects(
            for: request,
            load: { request, session in try await session.bytes(for: request) },
            discard: { _ in }
        )
    }

    private func redirectedMediaRequest(
        from request: URLRequest,
        response: URLResponse
    ) -> URLRequest? {
        guard let http = response as? HTTPURLResponse else { return nil }
        let redirected = HTTPMediaRedirectRequestPolicy.redirectedRequest(
            from: request,
            response: http
        )
        logMediaRedirect(from: request, response: http, redirected: redirected)
        return redirected
    }

    private func makeRangeRequest(path: String, rangeHeader: String) throws -> URLRequest {
        try makeRangeRequest(url: fileURL(for: path), rangeHeader: rangeHeader)
    }

    private func makeRangeRequest(url: URL, rangeHeader: String) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(rangeHeader, forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if !username.isEmpty || !password.isEmpty {
            let credential = Data("\(username):\(password)".utf8).base64EncodedString()
            request.setValue("Basic \(credential)", forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = 30
        logFirstRangeRequestIfNeeded(url: url, rangeHeader: rangeHeader)
        return request
    }

    /// 排查这条链路第一步是"客户端到底发了什么"。每个连接实例记一次就够 ——
    /// 后面每一首歌的请求只有路径和 Range 在变。
    private func logFirstRangeRequestIfNeeded(url: URL, rangeHeader: String) {
        guard !didLogFirstRangeRequest else { return }
        didLogFirstRangeRequest = true
        let credentials = username.isEmpty && password.isEmpty ? "none" : "basic"
        plog("🌐 WebDAV range request endpoint=\(metadataEndpointKey(for: url) ?? "?") range=\(rangeHeader) accept-encoding=identity auth=\(credentials)")
    }

    func validateStrictRangeResponse(
        _ response: URLResponse,
        data: Data,
        path: String,
        offset: Int64,
        length: Int64
    ) throws -> Data {
        guard let http = response as? HTTPURLResponse else {
            throw SourceError.connectionFailed("Invalid WebDAV range response")
        }
        switch http.statusCode {
        case 206:
            try rejectNonMediaResponseIfNeeded(http, data: data, path: path)
            guard HTTPByteRangeResponsePolicy.validatedTotalLength(
                contentRange: http.value(forHTTPHeaderField: "Content-Range"),
                contentLength: http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init),
                bodyLength: data.count,
                requestedOffset: offset,
                requestedLength: length
            ) != nil else {
                throw URLError(.cannotParseResponse)
            }
            return data
        case 200:
            try rejectNonMediaResponseIfNeeded(http, data: data, path: path)
            guard HTTPByteRangeResponsePolicy.acceptsWholeResourceResponse(
                bodyLength: data.count,
                requestedOffset: offset,
                requestedLength: length
            ) else {
                throw URLError(.badServerResponse)
            }
            return data
        default:
            throw RemoteMediaHTTPError(
                service: "WebDAV",
                statusCode: http.statusCode,
                retryAfter: RemoteMediaHTTPError.retryDelay(from: http)
            )
        }
    }

    private func rejectNonMediaResponseIfNeeded(
        _ http: HTTPURLResponse,
        data: Data,
        path: String
    ) throws {
        let fileExtension = (path as NSString).pathExtension.lowercased()
        let expectsMediaResponse = PrimuseConstants.supportedAudioExtensions.contains(fileExtension)
            || PrimuseConstants.supportedMusicVideoExtensions.contains(fileExtension)
        if expectsMediaResponse, httpMediaResponseLooksLikeErrorBody(http, data: data) {
            let decision = metadataStatusLogSampler.record(
                key: "non-media#\(metadataEndpointKey(for: http.url) ?? "?")"
            )
            if decision.detailed {
                plog("🌐 WebDAV non-media body HTTP \(http.statusCode) origin=\(Self.originDescription(for: http.url) ?? "?") type=\(http.value(forHTTPHeaderField: "Content-Type") ?? "?") path=\(path) body=\(Self.printableBodyPrefix(data))")
            } else if decision.summarize {
                plog("🌐 WebDAV non-media body HTTP \(http.statusCode) x\(decision.count) (details suppressed)")
            }
            throw SourceError.connectionFailed("WebDAV returned a non-media response")
        }
    }

    private func boundedMetadataSlice(
        _ bytes: URLSession.AsyncBytes,
        offset: Int64,
        length: Int64
    ) async throws -> Data {
        guard length > 0 else { return Data() }
        if offset >= 0 {
            guard let end = SafeByteRange.exclusiveEnd(offset: offset, length: length) else {
                return Data()
            }
            var position: Int64 = 0
            var result = Data()
            result.reserveCapacity(Int(clamping: length))
            for try await byte in bytes {
                if position >= offset, position < end { result.append(byte) }
                position += 1
                if position >= end { break }
            }
            guard !result.isEmpty else {
                throw SourceError.connectionFailed("WebDAV metadata response was empty")
            }
            return result
        }

        guard offset != Int64.min else { return Data() }
        let windowLength = max(length, -offset)
        guard windowLength <= 64 * 1024 * 1024 else {
            throw SourceError.connectionFailed("WebDAV metadata suffix window is too large")
        }
        let capacity = Int(windowLength)
        var ring = [UInt8](repeating: 0, count: capacity)
        var total: Int64 = 0
        for try await byte in bytes {
            ring[Int(total % windowLength)] = byte
            total += 1
        }
        let retainedCount = Int(min(total, windowLength))
        let retainedStart = total > windowLength ? Int(total % windowLength) : 0
        var retained = Data()
        retained.reserveCapacity(retainedCount)
        for index in 0..<retainedCount {
            retained.append(ring[(retainedStart + index) % capacity])
        }
        let absoluteStart = max(0, total + offset)
        let retainedAbsoluteStart = total - Int64(retainedCount)
        let relativeStart = max(0, absoluteStart - retainedAbsoluteStart)
        let relativeEnd = min(Int64(retainedCount), relativeStart + length)
        guard relativeStart < relativeEnd else {
            throw SourceError.connectionFailed("WebDAV metadata response was empty")
        }
        return retained.subdata(in: Int(relativeStart)..<Int(relativeEnd))
    }

    private func temporaryResponseBodyLength(at fileURL: URL) throws -> Int64 {
        let values = try fileURL.resourceValues(forKeys: [.fileSizeKey])
        guard let fileSize = values.fileSize else {
            throw SourceError.connectionFailed("WebDAV metadata response size was unavailable")
        }
        return Int64(fileSize)
    }

    private func boundedMetadataSlice(
        _ fileURL: URL,
        offset: Int64,
        length: Int64
    ) throws -> Data {
        guard length > 0 else { return Data() }
        let total = try temporaryResponseBodyLength(at: fileURL)
        guard offset != Int64.min else {
            throw SourceError.connectionFailed("WebDAV metadata response was empty")
        }
        let start = offset < 0 ? max(0, total + offset) : offset
        guard start < total,
              let requestedEnd = SafeByteRange.exclusiveEnd(offset: start, length: length) else {
            throw SourceError.connectionFailed("WebDAV metadata response was empty")
        }
        let end = min(total, requestedEnd)
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(start))
        let data = try handle.read(upToCount: Int(clamping: end - start)) ?? Data()
        guard !data.isEmpty else {
            throw SourceError.connectionFailed("WebDAV metadata response was empty")
        }
        return data
    }

    private func listFilesUsingTrustedTransport(at path: String, completedRateLimitWaits: Int = 0, separatesUnauthorized: Bool = false) async throws -> [RemoteFileItem] {
        let baseURL = try serverURL()
        var directoryURL = try fileURL(for: path)
        if !directoryURL.absoluteString.hasSuffix("/") {
            directoryURL = URL(string: directoryURL.absoluteString + "/") ?? directoryURL
        }
        var request = try makeWebDAVRequest(
            url: directoryURL,
            method: "PROPFIND"
        )
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(
            """
            <?xml version="1.0" encoding="utf-8"?>
            <D:propfind xmlns:D="DAV:">
              <D:prop>
                <D:displayname/>
                <D:resourcetype/>
                <D:getcontentlength/>
                <D:getlastmodified/>
                <D:getetag/>
              </D:prop>
            </D:propfind>
            """.utf8
        )
        guard let quota = WebDAVDirectoryRequestPolicy.quota(url: directoryURL, username: username) else {
            throw URLError(.badURL)
        }
        let generation = connectionGeneration
        let timing = directoryTiming
        let data: Data
        do {
            // The existing outer directory loop owns bounded retries/waits.
            // Connection probes and fresh deletion confirmations use this same
            // admission point without acquiring an independent retry budget.
            data = try await quotaRegistry.execute(for: quota, replay: .never, operation: { [request] in
                let (data, response) = try await self.directoryResponse(for: request, generation: generation)
                guard let http = response as? HTTPURLResponse else {
                    throw SourceError.connectionFailed("Invalid WebDAV directory response")
                }
                if http.statusCode == 401, separatesUnauthorized { throw WebDAVDirectoryUnauthorized() }
                if http.statusCode == 403, separatesUnauthorized { throw RemoteLocationUnreadableError.accessDenied(path) } // 只是这个文件夹不让读
                if http.statusCode == 401 || http.statusCode == 403 { throw SourceError.authenticationFailed }
                if http.statusCode == 404 { throw SourceError.pathNotFound(path) }
                guard (200...299).contains(http.statusCode) else {
                    throw WebDAVDirectoryRequestPolicy.failure(
                        statusCode: http.statusCode,
                        retryAfter: HTTPResponseFailure.retryDelay(from: http, now: timing.date()),
                        completedWaits: completedRateLimitWaits
                    )
                }
                return data
            })
        } catch let failure as HTTPResponseFailure {
            throw RemoteDirectoryHTTPStatusError(service: "WebDAV", statusCode: failure.statusCode,
                                                retryAfter: failure.retryAfter, isRateLimited: failure.isRateLimited)
        }

        try Task.checkCancellation()
        guard connectionGeneration == generation else { throw CancellationError() }
        directoryCredentialsAccepted = generation
        let entries = try WebDAVMultistatusParser.parse(data)
        guard let currentSourcePath = RemotePathScopePolicy(rootPath: "/")
            .resolvedPath(forStoredPath: path) else {
            throw SourceError.connectionFailed("Invalid WebDAV directory path")
        }

        let resolvedEntries = entries.compactMap { entry -> (WebDAVMultistatusEntry, String)? in
            guard let sourcePath = sourcePath(forWebDAVHref: entry.href, baseURL: baseURL) else {
                return nil
            }
            return (entry, sourcePath)
        }
        guard resolvedEntries.contains(where: { $0.1 == currentSourcePath }) else {
            throw SourceError.connectionFailed(
                "WebDAV directory response did not describe the requested resource"
            )
        }

        let items = resolvedEntries.compactMap { resolved -> RemoteFileItem? in
            let (entry, sourcePath) = resolved
            guard sourcePath != currentSourcePath,
                  WebDAVDirectoryVisibilityPolicy.includes(path: sourcePath, isDirectory: entry.isDirectory)
            else { return nil }
            let fallbackName = (sourcePath as NSString).lastPathComponent
            let name = entry.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedName = (name?.isEmpty == false ? name : nil) ?? fallbackName
            guard !resolvedName.isEmpty, !resolvedName.hasPrefix(".") else { return nil }
            return RemoteFileItem(
                name: resolvedName,
                path: sourcePath,
                isDirectory: entry.isDirectory,
                size: entry.contentLength ?? -1,
                modifiedDate: WebDAVMultistatusParser.lastModifiedDate(entry.lastModified),
                revision: entry.etag
            )
        }
        return items.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    private func directoryResponse(for request: URLRequest, generation: UUID) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        guard connectionGeneration == generation else { throw CancellationError() }
        // Select after quota admission: a waiting request must not retain a
        // session that another directory has already retired for recovery.
        let session = try requireTransportSession(directorySession)
        let requestID = UUID()
        let task = Task {
            try await TrustedHTTPTransport.data(
                for: request, session: session, maxBytes: 16 * 1024 * 1024
            )
        }
        activeDirectoryTasks[requestID] = task
        defer { activeDirectoryTasks[requestID] = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func makeWebDAVRequest(url: URL, method: String) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 60
        if !username.isEmpty || !password.isEmpty {
            let encoded = Data("\(username):\(password)".utf8).base64EncodedString()
            request.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func resourceMetadata(at path: String) async throws -> WebDAVMultistatusEntry? {
        let requestStartedAt = Date()
        let baseURL = try serverURL()
        var request = try makeWebDAVRequest(url: fileURL(for: path), method: "PROPFIND")
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(
            """
            <?xml version="1.0" encoding="utf-8"?>
            <D:propfind xmlns:D="DAV:">
              <D:prop>
                <D:displayname/>
                <D:resourcetype/>
                <D:getcontentlength/>
                <D:getlastmodified/>
                <D:getetag/>
              </D:prop>
            </D:propfind>
            """.utf8
        )
        let (data, response) = try await TrustedHTTPTransport.data(
            for: request,
            session: try requireTransportSession(mutationSession ?? rangeSession),
            maxBytes: 1024 * 1024
        )
        guard let http = response as? HTTPURLResponse else {
            throw EmbeddedMetadataWritebackSourceError.invalidResponse
        }
        if http.statusCode == 404 { return nil }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw SourceError.authenticationFailed
        }
        guard http.statusCode == 207 || (200...299).contains(http.statusCode) else {
            throw metadataStatusError(
                http,
                path: path,
                request: request,
                bodyPrefix: data,
                startedAt: requestStartedAt
            )
        }
        guard let target = RemotePathScopePolicy(rootPath: "/")
            .resolvedPath(forStoredPath: path) else {
            throw EmbeddedMetadataWritebackSourceError.invalidResponse
        }
        return try WebDAVMultistatusParser.parse(data).first { entry in
            guard let sourcePath = sourcePath(forWebDAVHref: entry.href, baseURL: baseURL) else {
                return false
            }
            return sourcePath == target
        }
    }

    private func materializeCurrentResource(
        at path: String,
        expectedETag: String
    ) async throws -> URL {
        var request = try makeWebDAVRequest(url: fileURL(for: path), method: "GET")
        request.setValue(expectedETag, forHTTPHeaderField: "If-Match")
        let (downloadURL, response) = try await TrustedHTTPTransport.download(
            for: request,
            session: try requireTransportSession(rangeSession)
        )
        guard let http = response as? HTTPURLResponse else {
            try? FileManager.default.removeItem(at: downloadURL)
            throw EmbeddedMetadataWritebackSourceError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: downloadURL)
            if http.statusCode == 412 { throw EmbeddedMetadataWritebackSourceError.conflict }
            if http.statusCode == 401 || http.statusCode == 403 { throw SourceError.authenticationFailed }
            throw SourceError.connectionFailed("WebDAV download failed: HTTP \(http.statusCode)")
        }

        let fileExtension = (path as NSString).pathExtension
        let localURL = cacheDirectory.appendingPathComponent(
            "writeback-\(UUID().uuidString)\(fileExtension.isEmpty ? "" : ".\(fileExtension)")"
        )
        do {
            try FileManager.default.moveItem(at: downloadURL, to: localURL)
            return localURL
        } catch {
            try? FileManager.default.removeItem(at: downloadURL)
            throw error
        }
    }

    private func fetchWholeResource(
        at path: String,
        expectedETag: String?,
        maximumBytes: Int
    ) async throws -> Data {
        var request = try makeWebDAVRequest(url: fileURL(for: path), method: "GET")
        if let expectedETag {
            request.setValue(expectedETag, forHTTPHeaderField: "If-Match")
        }
        let (data, response) = try await TrustedHTTPTransport.data(
            for: request,
            session: try requireTransportSession(rangeSession),
            maxBytes: maximumBytes
        )
        guard let http = response as? HTTPURLResponse else {
            throw EmbeddedMetadataWritebackSourceError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 412 { throw EmbeddedMetadataWritebackSourceError.conflict }
            if http.statusCode == 401 || http.statusCode == 403 { throw SourceError.authenticationFailed }
            throw SourceError.connectionFailed("WebDAV readback failed: HTTP \(http.statusCode)")
        }
        return data
    }

    private func send(data: Data, for request: URLRequest) async throws -> URLResponse {
        if let mutationSession {
            var request = request
            request.httpBody = data
            return try await TrustedHTTPTransport.data(for: request, session: mutationSession).1
        }
        if let url = request.url, TrustedHTTPTransport.requiresPlainSocket(for: url) {
            var request = request
            request.httpBody = data
            return try await TrustedHTTPTransport.data(
                for: request,
                session: try requireTransportSession(rangeSession),
                maxBytes: 1024 * 1024
            ).1
        }
        return try await requireTransportSession(rangeSession).upload(for: request, from: data).1
    }

    private func send(fileAt localURL: URL, for request: URLRequest) async throws -> URLResponse {
        if let url = request.url, TrustedHTTPTransport.requiresPlainSocket(for: url) {
            return try await send(data: Data(contentsOf: localURL), for: request)
        }
        return try await requireTransportSession(rangeSession).upload(for: request, fromFile: localURL).1
    }

    func validateMutationResponse(_ response: URLResponse, operation: String) throws {
        guard let http = response as? HTTPURLResponse else {
            throw EmbeddedMetadataWritebackSourceError.invalidResponse
        }
        if http.statusCode == 412 || http.statusCode == 409 || http.statusCode == 423 {
            plog("⚠️ WebDAV writeback conflict stage=\(operation) status=\(http.statusCode) server=\(http.value(forHTTPHeaderField: "Server") ?? "-")")
            throw EmbeddedMetadataWritebackSourceError.conflict
        }
        if http.statusCode == 401 { throw SourceError.authenticationFailed }
        if http.statusCode == 403 { throw SourceFileMutationError.permissionDenied }
        if http.statusCode == 405 { throw SourceFileMutationError.readOnly }
        guard (200...299).contains(http.statusCode) else {
            throw SourceError.connectionFailed("WebDAV \(operation) failed: HTTP \(http.statusCode)")
        }
    }

    private static func temporaryWritebackPath(for path: String) -> String {
        let directory = (path as NSString).deletingLastPathComponent
        let fileName = (path as NSString).lastPathComponent
        let temporaryName = ".\(fileName).primuse-writeback-\(UUID().uuidString)"
        return (directory as NSString).appendingPathComponent(temporaryName)
    }

    private func invalidateLocalCache(for path: String) {
        completeMetadataFallbackTasks.removeValue(forKey: path)?.cancel()
        try? FileManager.default.removeItem(
            at: cacheDirectory.appendingPathComponent(Self.cacheFileName(for: path))
        )
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256(fileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func fileSize(at url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    /// href 里的主机名不参与判断: 反向代理、内网穿透和 CDN 后面的服务端会用自己
    /// 的上游地址拼绝对 href, 和用户填的地址天然对不上。后续请求一律是"用户填的
    /// baseURL + 这里算出来的 source path", href 的 scheme/主机/端口从不用来发请求,
    /// 拿它做校验只会把整页条目连同目录自身那条一起丢掉。越界与 `..` 由
    /// `WebDAVPathPolicy` 按路径拦。
    private func sourcePath(forWebDAVHref href: String, baseURL: URL) -> String? {
        WebDAVPathPolicy(basePath: baseURL.path)
            .sourcePath(forHref: href, baseURL: baseURL)
    }

    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        return AsyncThrowingStream { continuation in
            Task {
                do {
                    try await self.scanDirectory(path: path, continuation: continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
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

    /// Keep source-relative paths inside the configured server base directory.
    private func sourceRelativePath(_ path: String) -> String {
        if path == "/" { return "" }
        return path.hasPrefix("/") ? String(path.dropFirst()) : path
    }

    private func serverURL() throws -> URL {
        let scheme = useSsl ? "https" : "http"
        guard let baseURL = NetworkURLBuilder.makeURL(
            host: host,
            defaultScheme: scheme,
            port: port,
            path: basePath
        ) else {
            throw SourceError.connectionFailed("Invalid WebDAV URL")
        }

        // Directory-style URLs preserve basePath during relative resolution.
        let absolute = baseURL.absoluteString
        if absolute.hasSuffix("/") {
            return baseURL
        }
        return URL(string: absolute + "/") ?? baseURL
    }

    /// OpenList can omit the scheme/host and write `/d/...` into the STRM.
    /// Resolve only that well-known route at this WebDAV server's origin;
    /// ordinary absolute source paths must continue to stay under `basePath`.
    func openListSTRMURL(for reference: String) throws -> URL? {
        OpenListSTRMTargetResolver.resolve(reference, wrapperURL: try serverURL())
    }

    func localOpenListSTRMURL(for reference: String) async throws -> URL {
        guard let remoteURL = try openListSTRMURL(for: reference) else {
            throw SourceError.fileNotFound(reference)
        }

        let baseName = CacheFileNamePolicy.make(
            path: remoteURL.absoluteString,
            preferredExtension: remoteURL.pathExtension
        )
        let localURL = cacheDirectory.appendingPathComponent(baseName)
        if FileManager.default.fileExists(atPath: localURL.path) {
            return localURL
        }

        let temporaryTarget = cacheDirectory.appendingPathComponent(
            "\(baseName).part-\(UUID().uuidString)"
        )
        let request = try makeWebDAVRequest(url: remoteURL, method: "GET")
        let (downloadedURL, response) = try await downloadFollowingMediaRedirects(
            for: request
        )
        do {
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                if let status = (response as? HTTPURLResponse)?.statusCode,
                   status == 401 || status == 403 {
                    throw SourceError.authenticationFailed
                }
                throw SourceError.connectionFailed(
                    "OpenList STRM download failed: HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)"
                )
            }
            try FileManager.default.moveItem(at: downloadedURL, to: temporaryTarget)
            if FileManager.default.fileExists(atPath: localURL.path) {
                try? FileManager.default.removeItem(at: temporaryTarget)
            } else {
                try FileManager.default.moveItem(at: temporaryTarget, to: localURL)
            }
            return localURL
        } catch {
            try? FileManager.default.removeItem(at: downloadedURL)
            try? FileManager.default.removeItem(at: temporaryTarget)
            throw error
        }
    }

    func downloadBoundedOpenListSTRM(
        for reference: String,
        maximumBytes: Int64
    ) async throws -> URL {
        guard maximumBytes > 0,
              let remoteURL = try openListSTRMURL(for: reference) else {
            throw SourceError.fileNotFound(reference)
        }
        let request = try makeWebDAVRequest(url: remoteURL, method: "GET")
        let (downloadedURL, response) = try await downloadFollowingMediaRedirects(
            for: request,
            maximumBytes: Int(clamping: maximumBytes)
        )
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: downloadedURL)
            if let status = (response as? HTTPURLResponse)?.statusCode,
               status == 401 || status == 403 {
                throw SourceError.authenticationFailed
            }
            throw SourceError.connectionFailed(
                "OpenList STRM download failed: HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)"
            )
        }
        return downloadedURL
    }

    func fetchOpenListSTRMMetadataRange(
        for reference: String,
        offset: Int64,
        length: Int64,
        intent: MetadataRangeReadIntent
    ) async throws -> Data {
        guard let remoteURL = try openListSTRMURL(for: reference) else {
            throw SourceError.fileNotFound(reference)
        }
        guard let rangeHeader = SafeByteRange.httpHeader(offset: offset, length: length) else {
            return Data()
        }
        let request = try makeRangeRequest(url: remoteURL, rangeHeader: rangeHeader)
        return try await fetchMetadataRange(
            request: request,
            mediaPath: reference,
            offset: offset,
            length: length,
            intent: intent
        )
    }

    private func fileURL(for path: String) throws -> URL {
        var url = try serverURL()
        let relative = sourceRelativePath(path)
        for component in relative.split(separator: "/") {
            url.appendPathComponent(String(component), isDirectory: false)
        }
        return url
    }
}
