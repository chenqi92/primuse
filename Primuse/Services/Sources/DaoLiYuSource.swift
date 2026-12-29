import Foundation
import PrimuseKit

/// 道理鱼原生 API 的只读整库 connector。
actor DaoLiYuSource: RefreshingMetadataSongConnector, ServerLyricsConnector, ServerPlaylistConnector,
    ServerPlaylistAppendingConnector {
    let sourceID: String

    private static let pageSize = 100
    private let client: DaoLiYuServiceClient
    private let apiSession: URLSession
    private let mediaSession: URLSession
    private let serverBaseURL: URL?
    private let audioCacheDirectory: URL
    private var connected = false
    private var verifiedRouteGeneration: UInt64?
    /// Set by `scanSongs` when the catalogue moved while it was being paged.
    private var catalogDriftInLastWalk = false

    init(
        sourceID: String,
        host: String,
        port: Int?,
        useSSL: Bool,
        basePath: String?,
        username: String,
        password: String,
        alternateTLSValidationHostname: String? = nil,
        sessionPersistence: SourceLoginSessionStore.Persistence = .localKeychain,
        transport: DaoLiYuRequestTransport? = nil,
        sessionConfiguration: URLSessionConfiguration = .ephemeral
    ) {
        self.sourceID = sourceID
        self.serverBaseURL = DaoLiYuAPIProtocol.serverBaseURL(
            host: host,
            port: port,
            useSSL: useSSL,
            basePath: basePath
        )
        let endpoint = NetworkEndpointIdentity(
            scheme: useSSL ? "https" : "http",
            host: host,
            port: port
        )
        let apiSession = Self.makeSession(
            configuration: sessionConfiguration,
            delegate: SmartSSLDelegate(
                redirectPolicy: .sameEndpoint,
                alternateServerTrustHostname: alternateTLSValidationHostname,
                alternateServerTrustEndpoint: endpoint
            )
        )
        // 音频下载路由可能经 302 跳转到外部直链（如网盘 CDN / 反代）；跟过去时去掉本源的 token。
        let mediaSession = TrustedHTTPTransport.makeMediaSession(
            configuration: apiSession.configuration,
            trust: SmartSSLDelegate(
                redirectPolicy: .sameEndpoint,
                alternateServerTrustHostname: alternateTLSValidationHostname,
                alternateServerTrustEndpoint: endpoint
            )
        )
        self.apiSession = apiSession
        self.mediaSession = mediaSession
        self.client = DaoLiYuServiceClient(
            sourceID: sourceID,
            host: host,
            port: port,
            useSSL: useSSL,
            basePath: basePath,
            username: username,
            password: password,
            transport: transport ?? DaoLiYuRequestTransport(
                data: { try await TrustedHTTPTransport.data(for: $0, session: apiSession) },
                mediaData: { try await TrustedHTTPTransport.mediaData(for: $0, session: mediaSession) },
                download: { try await TrustedHTTPTransport.mediaDownload(for: $0, session: mediaSession) }
            ),
            sessionPersistence: transport == nil ? sessionPersistence : .none
        )
        let root = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        self.audioCacheDirectory = root
            .appendingPathComponent("primuse_audio_cache", isDirectory: true)
            .appendingPathComponent(sourceID, isDirectory: true)
        try? FileManager.default.createDirectory(
            at: audioCacheDirectory,
            withIntermediateDirectories: true
        )
    }

    deinit {
        apiSession.invalidateAndCancel()
        mediaSession.invalidateAndCancel()
    }

    private static func makeSession(
        configuration: URLSessionConfiguration,
        delegate: SmartSSLDelegate
    ) -> URLSession {
        let configuration = (configuration.copy() as? URLSessionConfiguration) ?? .ephemeral
        // Shared by catalogue scanning and playback, so size it for a full
        // library walk like the other server sources.
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 600
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    func connect() async throws {
        let routeGeneration = await SourceConnectionRuntime.shared.routeGeneration()
        if connected, !SourceSessionRouteValidation.needsRevalidation(
            verifiedGeneration: verifiedRouteGeneration,
            currentGeneration: routeGeneration
        ) { return }
        do {
            _ = try await client.validateConnection()
            connected = true
            verifiedRouteGeneration = routeGeneration
            await MainActor.run { SourceAuthAlert.clear(sourceID: sourceID) }
        } catch {
            if let serviceError = error as? DaoLiYuServiceError,
               serviceError == .authenticationFailed || serviceError == .missingCredential {
                let message = PMString("error.daoliyu.authenticationFailed")
                await MainActor.run {
                    SourceAuthAlert.report(sourceID: sourceID, message: message)
                }
            }
            throw error
        }
    }

    func disconnect() async {
        connected = false
        verifiedRouteGeneration = nil
        await client.invalidateSession()
    }

    // MARK: - 歌单

    func fetchServerPlaylists() async throws -> ServerPlaylistSnapshot {
        try await fetchServerPlaylists(progress: { _ in })
    }

    /// 只读镜像:自己的歌单(含「喜欢的音乐」)。服务端没有更新时间可比,每轮整份读。
    func fetchServerPlaylists(
        progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot {
        try await connect()
        return ServerPlaylistSnapshot(
            try await client.playlistSnapshot { await progress(ServerPlaylist($0)) }
        )
    }

    /// 服务端会跳过已在歌单里的歌,这里仍先读一次只发缺的,加完再读一次,每首都在才算成功。
    func appendToServerPlaylist(id: String, itemIDs: [String]) async throws -> ServerPlaylist {
        try await connect()
        let index = try await client.playlistIndex()
        guard let playlist = index.playlists.first(where: { $0.id == id }) else {
            throw SourceError.connectionFailed("DaoLiYu playlist not found")
        }
        let current = try await client.playlistTrackIDs(id: id)
        var seen = Set(current)
        let missing = itemIDs.filter { seen.insert($0).inserted }
        var trackIDs = current
        if !missing.isEmpty {
            var offset = 0
            while offset < missing.count {
                try Task.checkCancellation()
                let chunk = Array(missing[offset..<min(offset + 200, missing.count)])
                do {
                    try await client.addTracks(chunk, toPlaylist: id)
                } catch DaoLiYuServiceError.authenticationFailed {
                    // 刚用同一个登录读过这张歌单,这时被拒是当前账户不能改它。
                    throw ServerPlaylistAppendError.readOnly
                }
                offset += chunk.count
            }
            trackIDs = try await client.playlistTrackIDs(id: id)
            guard Set(trackIDs).isSuperset(of: missing) else { throw ServerPlaylistAppendError.notConfirmed }
        }
        return ServerPlaylist(id: id, name: playlist.name, trackIDs: trackIDs,
                              tracks: try await client.playlistTracks(ids: trackIDs), reportedTrackCount: trackIDs.count)
    }

    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        try await connect()
        return [
            RemoteFileItem(
                name: MusicSourceType.daoliyu.displayName,
                path: "/",
                isDirectory: true,
                size: 0,
                modifiedDate: nil
            ),
        ]
    }

    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        try await connect()
        guard let serverBaseURL else {
            throw DaoLiYuServiceError.invalidURL
        }
        return AsyncThrowingStream { continuation in
            let producer = Task {
                do {
                    var skip = 0
                    // The server keeps indexing while the walk pages; see
                    // `CatalogWalkDriftTracker`.
                    var walk = CatalogWalkDriftTracker()
                    while true {
                        try Task.checkCancellation()
                        // 这个源停下就得从第一页重来，网络断一下先隔一会儿再翻，次数有限。
                        let page = try await ScanRequestRetry.run(
                            .catalogPage, sourceID: self.sourceID, pauses: ScanRequestRetryPolicy.pausesWithinWalk(hasReadSome: skip > 0)
                        ) {
                            try await self.client.trackPage(skip: skip, take: Self.pageSize)
                        }
                        walk.observeTotal(page.total)
                        guard page.skip == skip,
                              page.rawCount == page.tracks.count,
                              page.rawCount <= Self.pageSize else {
                            throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.invalidPagePositionOrCount"))
                        }
                        if page.rawCount == 0 {
                            _ = walk.isFinished(offset: skip, rawCount: 0, pageSize: Self.pageSize)
                            break
                        }

                        for track in page.tracks {
                            try Task.checkCancellation()
                            guard walk.admit(track.id) else { continue }
                            guard let song = track.makeSong(
                                sourceID: self.sourceID,
                                serverBaseURL: serverBaseURL
                            ) else {
                                throw DaoLiYuServiceError.invalidResponse(
                                    PMString("error.catalog.trackMissingFormat", track.title)
                                )
                            }
                            let suffix = track.fileExtension ?? "audio"
                            continuation.yield(
                                ConnectorScannedSong(
                                    song: song,
                                    displayName: "\(track.title).\(suffix)",
                                    titleMetadataInspected: track.hasUsableCatalogTitle,
                                    folderLocation: self.libraryFolderLocation(for: track)
                                )
                            )
                        }

                        skip += page.rawCount
                        guard SubsonicCatalogPagingPolicy.isWithinSongLimit(skip) else {
                            throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.pageOverflow"))
                        }
                        if walk.isFinished(offset: skip, rawCount: page.rawCount, pageSize: Self.pageSize) {
                            break
                        }
                    }
                    self.recordCatalogDrift(walk.driftObserved)
                    continuation.finish()
                } catch {
                    Task.isCancelled
                        ? continuation.finish()
                        : continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in producer.cancel() }
        }
    }

    private func libraryFolderLocation(
        for track: DaoLiYuCatalogTrack
    ) -> ConnectorLibraryFolderLocation {
        let albumArtistName = track.albumArtist
        let artistName = albumArtistName ?? track.artistName
        var fallback: [ConnectorLibraryFolderComponent] = []
        if let artistName {
            let artistIdentity: String
            if albumArtistName != nil {
                artistIdentity = "album-artist-name:\(ConnectorLibraryFolderHierarchy.stableNameIdentity(artistName))"
            } else {
                artistIdentity = "track-artist-name:\(ConnectorLibraryFolderHierarchy.stableNameIdentity(artistName))"
            }
            fallback.append(
                ConnectorLibraryFolderComponent(
                    stableID: artistIdentity,
                    displayName: artistName
                )
            )
        }
        if let albumName = track.albumTitle {
            fallback.append(
                ConnectorLibraryFolderComponent(
                    stableID: "album:\(track.albumID ?? albumName)",
                    displayName: albumName
                )
            )
        }
        return ConnectorLibraryFolderHierarchy.location(
            rootStableID: "daoliyu:catalog",
            rootDisplayName: MusicSourceType.daoliyu.displayName,
            providerFilePath: nil,
            fallbackComponents: fallback
        )
    }

    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        let songs = try await scanSongs(from: path)
        return AsyncThrowingStream { continuation in
            let producer = Task {
                do {
                    for try await scanned in songs {
                        continuation.yield(
                            RemoteFileItem(
                                name: scanned.displayName,
                                path: scanned.song.filePath,
                                isDirectory: false,
                                size: scanned.song.fileSize,
                                modifiedDate: scanned.song.lastModified,
                                revision: scanned.song.revision
                            )
                        )
                    }
                    continuation.finish()
                } catch {
                    Task.isCancelled
                        ? continuation.finish()
                        : continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in producer.cancel() }
        }
    }

    func streamingURL(for path: String) async throws -> URL? {
        // 原生 stream 需要 Authorization 头，iOS/macOS 使用 Range/localURL 通道。
        nil
    }

    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        try await connect()
        return try await client.fetchRange(trackPath: path, offset: offset, length: length)
    }

    func localURL(for path: String) async throws -> URL {
        guard DaoLiYuAPIProtocol.trackID(from: path) != nil else {
            throw SourceError.fileNotFound(path)
        }
        let suffix = (path as NSString).pathExtension
        let target = audioCacheDirectory.appendingPathComponent(
            CacheFileNamePolicy.make(
                path: path,
                preferredExtension: suffix.isEmpty ? "bin" : suffix
            )
        )
        if FileManager.default.fileExists(atPath: target.path) { return target }

        try await connect()
        let temporaryURL = try await client.downloadTrack(trackPath: path)
        if FileManager.default.fileExists(atPath: target.path) {
            try? FileManager.default.removeItem(at: temporaryURL)
            return target
        }
        try FileManager.default.moveItem(at: temporaryURL, to: target)
        return target
    }

    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        let local = try await localURL(for: path)
        return AsyncThrowingStream { continuation in
            let producer = Task {
                do {
                    let handle = try FileHandle(forReadingFrom: local)
                    defer { try? handle.close() }
                    while true {
                        try Task.checkCancellation()
                        let data = try handle.read(upToCount: 64 * 1_024) ?? Data()
                        if data.isEmpty { break }
                        continuation.yield(data)
                    }
                    continuation.finish()
                } catch {
                    Task.isCancelled
                        ? continuation.finish()
                        : continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in producer.cancel() }
        }
    }

    func imageURL(for path: String) async throws -> URL? {
        if let url = URL(string: path), url.scheme != nil {
            if let serverBaseURL,
               let rebased = SourceConnectionURLRewriter.rebasedURL(
                for: url,
                onto: serverBaseURL,
                pathMarkers: ["/api/"]
               ) {
                return rebased
            }
            return url
        }
        return serverBaseURL.flatMap {
            DaoLiYuAPIProtocol.coverURL(serverBaseURL: $0, reference: path)
        }
    }

    func fetchServerLyrics(for path: String) async -> String? {
        guard case .content(let content) = await readServerLyrics(for: path) else {
            return nil
        }
        return content
    }

    func readServerLyrics(for path: String) async -> ServerLyricsReadResult {
        do {
            try await connect()
            return try await client.preferredLyrics(trackPath: path)
                .map(ServerLyricsReadResult.content) ?? .absent
        } catch {
            return .unavailable
        }
    }
}

extension DaoLiYuSource: ServerScrobblingConnector {
    /// 听满(50% 或 4 分钟)才记进服务器的播放记录,播放时间照听满那一刻记。旧服务器没有这个
    /// 接口(回 404),调用方按不再补报处理。
    func scrobble(songPath: String, submission: Bool, playedAt: Date) async throws {
        guard submission else { return }
        try await connect()
        try await client.reportPlayback(trackPath: songPath, playedAt: playedAt)
    }
}

extension DaoLiYuSource: ServerCatalogChangeDetectingConnector {
    /// The catalogue total from a one-row page. It sees rows arriving or
    /// leaving; an edited tag waits for the next scan.
    func fetchServerCatalogScanStatus(changedSince: Date?) async throws -> ServerCatalogScanStatus {
        try await connect()
        let total = try await client.trackPage(skip: 0, take: 1).total
        return ServerCatalogScanStatus(
            isScanning: false,
            itemCount: Int64(total),
            lastCompletedScanAt: nil
        )
    }
}

extension DaoLiYuSource: CatalogDriftReportingConnector {
    func takeCatalogDriftObservation() -> Bool {
        defer { catalogDriftInLastWalk = false }
        return catalogDriftInLastWalk
    }

    fileprivate func recordCatalogDrift(_ observed: Bool) {
        guard observed else { return }
        catalogDriftInLastWalk = true
        plog("↻ daoliyu: catalogue moved during the walk")
    }
}

extension DaoLiYuSource: ServerSongSearchingConnector {
    func searchServerSongs(query: String, limit: Int) async throws -> [Song] {
        guard let trimmed = ServerSearchAvailabilityPolicy.normalizedQuery(query) else { return [] }
        let capped = max(1, min(limit, 500))
        try await connect()
        guard let serverBaseURL else { throw DaoLiYuServiceError.invalidURL }
        let tracks = try await client.searchTracks(query: trimmed, limit: capped)
        var seen = Set<String>()
        return tracks.compactMap { track -> Song? in
            guard seen.insert(track.id).inserted else { return nil }
            return track.makeSong(sourceID: sourceID, serverBaseURL: serverBaseURL)
        }
    }
}

extension DaoLiYuSource: ServerSongPathProvidingConnector {
    func fetchServerFilePath(for path: String) async throws -> String? {
        guard let id = DaoLiYuAPIProtocol.trackID(from: path) else { return nil }
        try await connect()
        let track = try await client.track(id: id)
        return SongPathPresentationPolicy.providerPath(track.serverFilePath)
    }
}
