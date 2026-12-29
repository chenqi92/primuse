import Foundation
import os
import PrimuseKit

/// Connector for the Feiniu Music catalogue and user library.
/// The legacy `.fnos` NAS placeholder remains separate so old source records
/// are never reinterpreted as a server-side music library.
actor FnMusicSource: RefreshingMetadataSongConnector, ServerLyricsConnector, ServerScrobblingConnector,
    UnchangedServerPlaylistSkippingConnector, ServerPlaylistAppendingConnector, ServerFavoriteConnector,
    MediaServerWritebackConnector {
    let sourceID: String

    private let api: FnMusicAPI
    private let username: String
    private let password: String
    private let audioCacheDirectory: URL
    private let artworkCacheDirectory: URL
    private struct LoginOperation {
        let id: UUID
        let task: Task<Void, Error>
        var waiters: Set<UUID>
    }
    private var loginOperation: LoginOperation?
    private let loginTimeout: TimeInterval
    /// Route generation on which the session was last proven.
    private var verifiedRouteGeneration: UInt64?

    static let connectionTimeout: TimeInterval = 60

    struct LoginTimeoutError: LocalizedError {
        var errorDescription: String? { SourceError.timeout.localizedDescription }
    }

    /// 飞牛的曲目接口不返回专辑艺术家, 只有 `album/detail` 的 `artists` 有。
    /// 少了它同一张专辑会按每首歌各自的艺术家散成多张同名专辑, 所以扫描时
    /// 按专辑补一次。一张专辑只问一次, 整次扫描共用这两张表。
    private var albumArtistByGUID: [String: String] = [:]
    private var albumsWithoutArtist: Set<String> = []
    private static let albumDetailConcurrency = 6
    /// 整个源的专辑最多翻这么多页, 防住 total 不实时时的空转。
    private static let albumPageLimit = 500
    private var albumListPrimed = false
    /// Set by `scanSongs` when the catalogue moved while it was being paged.
    private var catalogDriftInLastWalk = false
    /// 老版本飞牛没有专辑详情这个接口。一次成功都没有就别再撞了, 否则每页都要
    /// 白发一轮请求。取消不算失败, 每次扫描开始时重新给它一次机会。
    private static let albumDetailFailureLimit = 8
    private var albumDetailFailures = 0
    private var albumDetailSucceeded = false
    private var albumDetailUnavailable = false

    /// `.resolved` 的 name 为 nil 表示这张专辑问过了、服务端就是没有专辑艺术家。
    private enum AlbumArtistLookup: Sendable {
        case resolved(guid: String, name: String?)
        case failed
        case cancelled
    }

    init(
        sourceID: String,
        host: String,
        port: Int?,
        useSSL: Bool,
        basePath: String?,
        connectionMode: FnMusicConnectionMode,
        accessCode: String?,
        username: String,
        password: String,
        alternateTLSValidationHostname: String? = nil,
        session: URLSession? = nil,
        loginTimeout: TimeInterval = FnMusicSource.connectionTimeout,
        sessionStore: SourceLoginSessionStore = .shared
    ) {
        self.sourceID = sourceID
        self.username = username
        self.password = password
        self.loginTimeout = loginTimeout
        self.api = FnMusicAPI(
            sourceID: sourceID,
            host: host,
            port: port,
            useSSL: useSSL,
            basePath: basePath,
            connectionMode: connectionMode,
            accessCode: accessCode,
            alternateTLSValidationHostname: alternateTLSValidationHostname,
            session: session, sessionStore: sessionStore
        )

        let root = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        self.audioCacheDirectory = root
            .appendingPathComponent("primuse_audio_cache", isDirectory: true)
            .appendingPathComponent(sourceID, isDirectory: true)
        self.artworkCacheDirectory = root
            .appendingPathComponent("fnmusic_artwork", isDirectory: true)
            .appendingPathComponent(sourceID, isDirectory: true)
            .appendingPathComponent(
                MusicSourceSecurityRevision.cacheNamespace(for: sourceID),
                isDirectory: true
            )
        try? FileManager.default.createDirectory(at: audioCacheDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: artworkCacheDirectory, withIntermediateDirectories: true)
    }

    // MARK: - Connection

    func prepareDiagnosticConnection() async throws {
        try await api.prepareConnection()
    }

    func connect() async throws {
        try Task.checkCancellation()
        let routeGeneration = await SourceConnectionRuntime.shared.routeGeneration()
        if await api.isLoggedIn {
            guard SourceSessionRouteValidation.needsRevalidation(
                verifiedGeneration: verifiedRouteGeneration,
                currentGeneration: routeGeneration
            ) else { return }
            // The network changed under a live session: prove this route with
            // the smallest catalogue request before the router trusts it again.
            do {
                _ = try await api.trackPage(page: 1, size: 1)
                verifiedRouteGeneration = routeGeneration
                return
            } catch SourceError.authenticationFailed {
                // The session expired as well; sign in again below.
                await api.invalidateSession()
            }
        }
        guard !username.isEmpty, !password.isEmpty else {
            await reportAuthenticationProblem(PMString("error.fnMusic.missingCredential"))
            throw SourceError.authenticationFailed
        }
        let waiterID = UUID()
        let operation: LoginOperation
        if var existing = loginOperation {
            existing.waiters.insert(waiterID)
            loginOperation = existing
            operation = existing
        } else {
            let task = Task { [api, username, password, loginTimeout] in
                try await AsyncOperationTimeout.run(seconds: loginTimeout) {
                    try await api.login(username: username, password: password)
                }
            }
            operation = LoginOperation(id: UUID(), task: task, waiters: [waiterID])
            loginOperation = operation
        }
        do {
            try await Self.waitForLogin(operation.task)
            try Task.checkCancellation()
            verifiedRouteGeneration = routeGeneration
            await finishLoginWaiter(waiterID, operationID: operation.id, failed: false)
            await MainActor.run { SourceAuthAlert.clear(sourceID: sourceID) }
        } catch {
            await finishLoginWaiter(waiterID, operationID: operation.id, failed: true)
            if (error as? URLError)?.code == .timedOut { throw LoginTimeoutError() }
            if case SourceError.authenticationFailed = error {
                await reportAuthenticationProblem(PMString("error.fnMusic.authenticationFailed"))
            }
            throw error
        }
    }

    func disconnect() async {
        let operationID = loginOperation?.id
        loginOperation?.task.cancel()
        await api.logout()
        if loginOperation?.id == operationID { loginOperation = nil }
    }

    private func finishLoginWaiter(_ waiterID: UUID, operationID: UUID, failed: Bool) async {
        guard var operation = loginOperation, operation.id == operationID else { return }
        operation.waiters.remove(waiterID)
        loginOperation = operation
        guard operation.waiters.isEmpty else { return }
        if failed {
            operation.task.cancel()
            await api.cancelPendingLogin()
        }
        if loginOperation?.id == operationID { loginOperation = nil }
    }

    private static func waitForLogin(_ task: Task<Void, Error>) async throws {
        let race = CancellableResultRace<Void>()
        let observer = Task { race.resolve(await task.result) }
        defer { observer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { race.install($0) }
        } onCancel: {
            race.cancel()
        }
    }

    private func reportAuthenticationProblem(_ message: String) async {
        await MainActor.run {
            SourceAuthAlert.report(sourceID: sourceID, message: message)
        }
    }

    // MARK: - Catalogue scanning

    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        try await connect()
        // This is a server catalogue, not a filesystem. The synthetic root is
        // used only by connection diagnostics; scans use scanSongs("/").
        _ = try await trackPage(page: 1, size: 1)
        return [
            RemoteFileItem(
                name: MusicSourceType.fnMusic.displayName,
                path: "/",
                isDirectory: true,
                size: 0,
                modifiedDate: nil
            ),
        ]
    }

    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        try await connect()
        let initialSession = await api.sessionGeneration
        albumDetailFailures = 0
        albumDetailUnavailable = false
        albumListPrimed = false
        return AsyncThrowingStream { continuation in
            let producer = Task {
                do {
                    var page = 1
                    var pageSize = FnMusicPagingPolicy.pageSize
                    var received = 0
                    // A NAS still indexing new uploads moves the total and the
                    // rows under the walk; see `CatalogWalkDriftTracker`.
                    var walk = CatalogWalkDriftTracker()
                    var cueGroups = FnMusicCueTrackGroups()
                    while true {
                        try Task.checkCancellation()
                        let result = try await self.catalogPage(page, size: pageSize)
                        plog("source=\(LogRedactionPolicy.digest(self.sourceID)) FN catalog page=\(page) received=\(result.rawCount) parsed=\(result.tracks.count) accumulated=\(received) reported_total=\(result.total.map(String.init) ?? "unknown")")

                        guard let pageTotal = result.total else {
                            throw SourceError.connectionFailed(PMString("error.catalog.missingTotal"))
                        }
                        walk.observeTotal(pageTotal)

                        guard result.rawCount <= pageSize else {
                            throw SourceError.connectionFailed(PMString("error.catalog.invalidPageCount"))
                        }
                        if page == 1 {
                            pageSize = FnMusicPagingPolicy.pageSize(firstPageCount: result.rawCount, total: pageTotal)
                        }
                        if result.rawCount == 0 {
                            _ = walk.isFinished(offset: received, rawCount: 0, pageSize: pageSize)
                            break
                        }

                        received += result.rawCount
                        guard SubsonicCatalogPagingPolicy.isWithinSongLimit(received) else {
                            throw SourceError.connectionFailed(PMString("error.catalog.pageOverflow"))
                        }
                        await self.primeAlbumArtists()
                        let albumArtists = await self.albumArtistNames(for: result.tracks)
                        for track in result.tracks {
                            try Task.checkCancellation()
                            guard walk.admit(track.guid) else { continue }
                            if cueGroups.buffer(track) { continue }
                            let scanned = try self.scannedSong(
                                from: track,
                                albumArtistName: track.albumGUID.flatMap { albumArtists[$0] }
                            )
                            continuation.yield(scanned)
                        }

                        if walk.isFinished(offset: received, rawCount: result.rawCount, pageSize: pageSize) {
                            break
                        }
                        page += 1
                    }
                    let cueCatalog = try await cueGroups.resolvedCatalog(using: self.libraryClient)
                    if let unlocated = FnMusicCueTrackGroups.unlocatedSummary(cueCatalog.tracks) {
                        // 这些分轨没有起点，播放时从整轨开头放；记下数量和卡住的原因，方便对照反馈。
                        plog("source=\(LogRedactionPolicy.digest(self.sourceID)) FN cue tracks without start \(unlocated)")
                    }
                    let cueAlbumArtists = await self.albumArtistNames(for: cueCatalog.tracks)
                    for track in cueCatalog.tracks {
                        try Task.checkCancellation()
                        continuation.yield(try self.scannedSong(
                            from: track,
                            albumArtistName: track.albumGUID.flatMap { cueAlbumArtists[$0] }
                        ))
                    }
                    // 同一轮分页中重新登录后，即使总数相同也不能证明前后可见的是同一批歌。
                    // 问会话本身，不问谁在等登录：等的人在登录成功的那一刻取消了，会话照样换过了。
                    let sessionChanged = await self.api.sessionGeneration != initialSession
                    if sessionChanged { plog("fnMusic: login changed during catalogue walk; skipping removals") }
                    self.recordCatalogDrift(walk.driftObserved || !cueCatalog.complete || sessionChanged)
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

    private func scannedSong(
        from track: FnMusicTrack,
        albumArtistName: String?
    ) throws -> ConnectorScannedSong {
        let suffix = track.fileExtension ?? ""
        guard let song = track.makeSong(
            sourceID: sourceID,
            albumArtistName: albumArtistName
        ) else {
            throw SourceError.connectionFailed(PMString("error.catalog.trackMissingFormat", track.title))
        }
        return ConnectorScannedSong(
            song: song,
            displayName: track.sourceFileName ?? "\(track.title).\(suffix)",
            titleMetadataInspected: track.hasUsableCatalogTitle,
            folderLocation: libraryFolderLocation(for: track, albumArtistName: albumArtistName)
        )
    }

    /// 整个源的专辑艺术家一次翻完。`album/list` 每页就带回一批 `artists`,
    /// 比一张张问详情省得多; 这条路走不通(老版本没有这个端点、或者列表项不带
    /// artists)也不报错, 缺的专辑由下面按需问详情补上。每次扫描只做一次。
    private func primeAlbumArtists() async {
        guard !albumListPrimed else { return }
        albumListPrimed = true
        var page = 1
        var pageSize = FnMusicPagingPolicy.pageSize
        var received = 0
        var expectedTotal: Int?
        while page <= Self.albumPageLimit, !Task.isCancelled {
            let result: FnMusicAlbumPage
            do {
                result = try await api.albumPage(page: page, size: pageSize)
            } catch {
                return
            }
            guard result.rawCount > 0, result.rawCount <= pageSize else { return }
            if page == 1 {
                pageSize = FnMusicPagingPolicy.pageSize(firstPageCount: result.rawCount, total: result.total)
            }
            if let expectedTotal, expectedTotal != result.total { return }
            expectedTotal = result.total
            // 只记有名字的。列表项万一根本不带 artists(端点变了、或者这一版
            // 的列表是精简结构), 把空的记成「服务端就是没有」会连详情那条路
            // 一起堵死 —— 那时这里什么都不填, 退化成逐张问详情而已。
            for album in result.albums {
                guard let name = album.artistName, albumArtistByGUID[album.guid] == nil else { continue }
                albumArtistByGUID[album.guid] = name
            }
            received += result.rawCount
            if let total = result.total, received >= total { return }
            guard result.rawCount == pageSize else { return }
            page += 1
        }
    }

    /// 专辑 GUID → 专辑艺术家, 只含这一页真的查到的。曲目自己带了专辑艺术家
    /// (飞牛哪天开始给了)就不问, 问过没有的也不再问。一个专辑详情取不到不该
    /// 让整次扫描失败, 那一张这轮就按曲目艺术家走。
    private func albumArtistNames(for tracks: [FnMusicTrack]) async -> [String: String] {
        var pending: [String] = []
        if !albumDetailUnavailable {
            for track in tracks {
                guard track.albumArtistName == nil, let guid = track.albumGUID,
                      albumArtistByGUID[guid] == nil, !albumsWithoutArtist.contains(guid),
                      !pending.contains(guid) else { continue }
                pending.append(guid)
            }
        }
        var offset = 0
        while offset < pending.count, !Task.isCancelled, !albumDetailUnavailable {
            let slice = Array(pending[offset..<min(offset + Self.albumDetailConcurrency, pending.count)])
            offset += slice.count
            await withTaskGroup(of: AlbumArtistLookup.self) { group in
                for guid in slice {
                    group.addTask { [api] in
                        do {
                            return .resolved(
                                guid: guid,
                                name: try await api.albumArtistName(albumGUID: guid)
                            )
                        } catch {
                            return OperationCancellationPolicy.isCancellation(error)
                                ? .cancelled
                                : .failed
                        }
                    }
                }
                for await lookup in group {
                    switch lookup {
                    case .resolved(let guid, let name):
                        albumDetailSucceeded = true
                        albumDetailFailures = 0
                        if let name {
                            albumArtistByGUID[guid] = name
                        } else {
                            albumsWithoutArtist.insert(guid)
                        }
                    case .failed:
                        albumDetailFailures += 1
                    case .cancelled:
                        break
                    }
                }
            }
            if !albumDetailSucceeded, albumDetailFailures >= Self.albumDetailFailureLimit {
                albumDetailUnavailable = true
                plog("FN Music album detail unavailable source=\(sourceID.prefix(8)) failures=\(albumDetailFailures)")
            }
        }
        var names: [String: String] = [:]
        for track in tracks {
            guard let guid = track.albumGUID, let name = albumArtistByGUID[guid] else { continue }
            names[guid] = name
        }
        return names
    }

    private func libraryFolderLocation(
        for track: FnMusicTrack,
        albumArtistName: String?
    ) -> ConnectorLibraryFolderLocation {
        let albumArtistName = albumArtistName ?? track.albumArtistName
        let trackArtistName = track.artistNames.isEmpty
            ? nil
            : track.artistNames.joined(separator: ", ")
        let artistName = albumArtistName ?? trackArtistName
        var fallback: [ConnectorLibraryFolderComponent] = []
        if let artistName {
            let artistIdentity: String
            if albumArtistName != nil {
                artistIdentity = "album-artist-name:\(ConnectorLibraryFolderHierarchy.stableNameIdentity(artistName))"
            } else {
                let identity = track.artistNames.count == 1
                    ? track.artistGUID
                    : nil
                let resolvedIdentity = identity
                    ?? ConnectorLibraryFolderHierarchy.stableNameIdentity(artistName)
                artistIdentity = "track-artist:\(resolvedIdentity)"
            }
            fallback.append(
                ConnectorLibraryFolderComponent(
                    stableID: artistIdentity,
                    displayName: artistName
                )
            )
        }
        if let albumName = track.albumName {
            fallback.append(
                ConnectorLibraryFolderComponent(
                    stableID: "album:\(track.albumGUID ?? albumName)",
                    displayName: albumName
                )
            )
        }
        return ConnectorLibraryFolderHierarchy.location(
            rootStableID: "fnmusic:catalog",
            rootDisplayName: MusicSourceType.fnMusic.displayName,
            providerFilePath: nil,
            fallbackComponents: fallback
        )
    }

    /// 扫描时翻一页。这个源停下就得从第一页重来，网络断一下先隔一会儿再翻，次数有限。
    private func catalogPage(_ page: Int, size: Int) async throws -> FnMusicTrackPage {
        try await ScanRequestRetry.run(
            .catalogPage, sourceID: sourceID, pauses: ScanRequestRetryPolicy.pausesWithinWalk(hasReadSome: page > 1)
        ) {
            try await self.trackPage(page: page, size: size)
        }
    }

    private func trackPage(page: Int, size: Int) async throws -> FnMusicTrackPage {
        do {
            return try await api.trackPage(page: page, size: size)
        } catch SourceError.authenticationFailed {
            try await connect()
            return try await api.trackPage(page: page, size: size)
        }
    }

    private var libraryClient: FnMusicLibraryClient {
        FnMusicLibraryClient { [self] request in
            try await connect()
            do {
                return try await api.libraryPayload(request)
            } catch SourceError.authenticationFailed {
                try await connect()
                return try await api.libraryPayload(request)
            }
        }
    }

    func fetchServerPlaylists() async throws -> ServerPlaylistSnapshot {
        try await fetchServerPlaylists(progress: { _ in })
    }

    func fetchServerPlaylists(
        progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot {
        try await fetchServerPlaylists(isUnchanged: { _, _ in false }, progress: progress)
    }

    /// 明细一首歌一整行,一个源几十个歌单就是两万行,每次打开 App 都读一遍手机会发热:没变过的不读。
    func fetchServerPlaylists(
        isUnchanged: @escaping ServerPlaylistUnchangedCheck,
        progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot {
        let sourceID = sourceID
        let sourceTag = LogRedactionPolicy.digest(sourceID)
        // 交给界面的那一份,整轮收尾时接着用:每首都要重新建成歌,不为同一份明细建两遍。
        let mapped = OSAllocatedUnfairLock(initialState: [String: ServerPlaylist]())
        let snapshot = try await libraryClient.playlists(
            diagnosticLogger: { plog("source=\(sourceTag) \($0)") },
            isUnchanged: isUnchanged,
            onPlaylist: { playlist in
                let mirrored = Self.serverPlaylist(playlist, sourceID: sourceID)
                mapped.withLock { $0[playlist.id] = mirrored }
                await progress(mirrored)
            }
        )
        let ready = mapped.withLock { $0 }
        return ServerPlaylistSnapshot(
            playlists: snapshot.playlists.map { ready[$0.id] ?? Self.serverPlaylist($0, sourceID: sourceID) },
            failedPlaylistIDs: snapshot.failedPlaylistIDs,
            unchangedPlaylistIDs: snapshot.unchangedPlaylistIDs,
            indexFingerprints: snapshot.indexFingerprints,
            isIndexComplete: snapshot.isIndexComplete
        )
    }

    /// 网页端加歌之前不查歌单里有没有,服务端去不去重也没证实:先读一次明细只加还不在里面的,
    /// 加完再读一次,每首都在才算成功。
    func appendToServerPlaylist(id: String, itemIDs: [String]) async throws -> ServerPlaylist {
        let current = try await libraryClient.playlist(id: id)
        var seen = Set(current.trackIDs)
        let missing = itemIDs.filter { seen.insert($0).inserted }
        guard !missing.isEmpty else { return Self.serverPlaylist(current, sourceID: sourceID) }
        try await connect()
        var offset = 0
        while offset < missing.count {
            try Task.checkCancellation()
            let chunk = Array(missing[offset..<min(offset + 100, missing.count)])
            do {
                try await api.addTracks(chunk, toPlaylist: id)
            } catch SourceError.authenticationFailed {
                // 会话失效时服务端没有执行这次写入,重新登录后再发一次。
                try await connect()
                try await api.addTracks(chunk, toPlaylist: id)
            }
            offset += chunk.count
        }
        let refreshed = try await libraryClient.playlist(id: id)
        guard Set(refreshed.trackIDs).isSuperset(of: missing) else { throw ServerPlaylistAppendError.notConfirmed }
        return Self.serverPlaylist(refreshed, sourceID: sourceID)
    }

    private static func serverPlaylist(_ playlist: FnMusicPlaylist, sourceID: String) -> ServerPlaylist {
        ServerPlaylist(id: playlist.id, name: playlist.name, coverArtReference: playlist.coverReference,
                       trackIDs: playlist.trackIDs, tracks: playlist.tracks,
                       reportedTrackCount: playlist.reportedTrackCount,
                       playableSongs: playlist.playableSongs(sourceID: sourceID))
    }

    func fetchServerFavorites() async throws -> ServerFavoriteSnapshot {
        let sourceTag = LogRedactionPolicy.digest(sourceID)
        let snapshot = try await libraryClient.favoriteSnapshot(
            diagnosticLogger: { plog("source=\(sourceTag) \($0)") }
        )
        return ServerFavoriteSnapshot(itemIDs: snapshot.trackIDs, isComplete: snapshot.isComplete,
                                      playableSongs: snapshot.playableSongs(sourceID: sourceID))
    }

    func setServerFavorite(itemID: String, isFavorite: Bool) async throws -> ServerFavoriteSnapshot {
        let confirmed = try await libraryClient.setFavorite(trackID: itemID, isFavorite: isFavorite)
        return ServerFavoriteSnapshot(itemIDs: confirmed.trackIDs, isComplete: confirmed.isComplete,
                                      playableSongs: confirmed.playableSongs(sourceID: sourceID))
    }

    // MARK: - Audio

    func streamingURL(for path: String) async throws -> URL? {
        // The media route needs a Cookie header. Returning a bare URL would
        // work only inside an already-authenticated WebView and fails in the
        // native decoder, so playback deliberately uses fetchRange/localURL.
        nil
    }

    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        guard length > 0,
              let trackGUID = FnMusicAPIProtocol.trackGUID(from: path) else {
            return Data()
        }
        try await connect()
        let response: FnMusicRangeResponse
        do {
            response = try await api.fetchRange(trackGUID: trackGUID, offset: offset, length: length)
        } catch SourceError.authenticationFailed {
            try await connect()
            response = try await api.fetchRange(trackGUID: trackGUID, offset: offset, length: length)
        }
        return response.data
    }

    func localURL(for path: String) async throws -> URL {
        guard let trackGUID = FnMusicAPIProtocol.trackGUID(from: path) else {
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
        let temporaryURL: URL
        do {
            temporaryURL = try await api.downloadTrack(trackGUID: trackGUID)
        } catch SourceError.authenticationFailed {
            try await connect()
            temporaryURL = try await api.downloadTrack(trackGUID: trackGUID)
        }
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

    // MARK: - Artwork / lyrics / playback history

    func fetchArtworkData(for reference: String, maximumBytes: Int, purpose: ArtworkFetchPurpose) async throws -> Data? {
        guard maximumBytes > 0 else { return nil }
        guard let coverID = FnMusicAPIProtocol.coverID(from: reference) else {
            return try await defaultArtworkData(for: reference, maximumBytes: maximumBytes, purpose: purpose)
        }
        try await connect()
        let pixels = purpose == .thumbnail ? 480 : (purpose == .originalAnimation ? 2048 : 1536)
        let revision = FnMusicAPIProtocol.coverRevision(from: reference)
        let data: Data
        do { data = try await api.coverData(coverID: coverID, size: pixels, revision: revision) }
        catch SourceError.authenticationFailed {
            try await connect()
            data = try await api.coverData(coverID: coverID, size: pixels, revision: revision)
        }
        return data.count <= maximumBytes ? data : nil
    }

    func imageURL(for path: String) async throws -> URL? {
        guard let coverID = FnMusicAPIProtocol.coverID(from: path) else {
            return path.contains("://") ? URL(string: path) : nil
        }
        let target = artworkCacheDirectory.appendingPathComponent(
            CacheFileNamePolicy.make(path: path, preferredExtension: "image")
        )
        if FileManager.default.fileExists(atPath: target.path) { return target }

        try await connect()
        let revision = FnMusicAPIProtocol.coverRevision(from: path)
        let data: Data
        do {
            data = try await api.coverData(coverID: coverID, revision: revision)
        } catch SourceError.authenticationFailed {
            try await connect()
            data = try await api.coverData(coverID: coverID, revision: revision)
        }
        try data.write(to: target, options: .atomic)
        return target
    }

    func fetchServerLyrics(for path: String) async -> String? {
        guard case .content(let content) = await readServerLyrics(for: path) else {
            return nil
        }
        return content
    }

    func readServerLyrics(for path: String) async -> ServerLyricsReadResult {
        guard let trackGUID = FnMusicAPIProtocol.trackGUID(from: path) else {
            return .unavailable
        }
        do {
            try await connect()
            return try await api.preferredLyrics(trackGUID: trackGUID)
                .map(ServerLyricsReadResult.content) ?? .absent
        } catch SourceError.authenticationFailed {
            do {
                try await connect()
                return try await api.preferredLyrics(trackGUID: trackGUID)
                    .map(ServerLyricsReadResult.content) ?? .absent
            } catch {
                return .unavailable
            }
        } catch {
            return .unavailable
        }
    }

    /// 飞牛只记「已播放」,事件时间照听满那一刻记。
    func scrobble(songPath: String, submission: Bool, playedAt: Date) async throws {
        guard submission else { return }
        guard let trackGUID = FnMusicAPIProtocol.trackGUID(from: songPath) else {
            throw ServerPlaybackReportError.invalidSongReference
        }
        try await connect()
        do {
            try await api.reportPlayback(trackGUID: trackGUID, occurredAt: playedAt)
        } catch SourceError.authenticationFailed {
            // 会话过期:重新登录后再报一次。
            try await connect()
            try await api.reportPlayback(trackGUID: trackGUID, occurredAt: playedAt)
        }
    }

}

extension FnMusicSource {
    func writeScrapedMetadata(original: Song, updated: Song, coverData: Data?, lyricsLines: [LyricLine]?, lyricsContent: String?) async -> MediaServerWritebackResult {
        let cover = coverData.flatMap { $0.isEmpty ? nil : $0 }
        let changed = TagMetadataWritebackField.changedFields(from: original, to: updated, includesCover: cover != nil)
        let writable = changed.intersection(TagMetadataWritebackField.metadataFields)
        // 封面经 /static/cover/track 上传后随同一次保存写进 coverId，不再算不支持。
        let unsupported = changed.subtracting(writable).subtracting([.cover])
        var result = MediaServerWritebackResult()
        if !writable.isEmpty || cover != nil {
            do {
                try await connect()
                let suffix = (original.filePath as NSString).pathExtension
                let cache = audioCacheDirectory.appendingPathComponent(CacheFileNamePolicy.make(
                    path: original.filePath, preferredExtension: suffix.isEmpty ? "bin" : suffix))
                defer { try? FileManager.default.removeItem(at: cache) }
                result = try await api.updateTrackMetadata(original: original, updated: updated, fields: writable, coverData: cover)
                albumArtistByGUID.removeAll()
                albumsWithoutArtist.removeAll()
            } catch {
                result.errors.append(error.localizedDescription)
                var failed = writable
                if cover != nil { failed.insert(.cover) }
                result.fieldResults = failed.map { TagMetadataFieldWritebackResult(field: $0, disposition: .failed(error.localizedDescription)) }
            }
        }
        let detail = String(localized: "metadata_writeback_error_unsupported")
        result.fieldResults.append(contentsOf: unsupported.map { TagMetadataFieldWritebackResult(field: $0, disposition: .unsupported(detail)) })
        if !unsupported.isEmpty || lyricsLines != nil || lyricsContent != nil { result.unsupported.append(detail) }
        return result
    }

    func removeLyrics(for song: Song) async -> MediaServerWritebackResult {
        MediaServerWritebackResult(unsupported: [String(localized: "metadata_writeback_error_unsupported")])
    }
}

extension FnMusicSource {
    /// 删歌：飞牛音乐网页端「文件夹」页的删除，连同 NAS 上的音频文件一起删（`FnMusicAPI.deleteTrack`）。
    /// 只认曲库扫描建的音频曲目路径；删完按名字猜的歌词、封面 sidecar（同一个 GUID 换了扩展名）
    /// 一律当作不存在，绝不为它们再发一次删除。
    func deleteFile(at path: String) async throws {
        guard let trackGUID = FnMusicAPIProtocol.deletableTrackGUID(from: path) else {
            throw SourceError.fileNotFound(path)
        }
        try await connect()
        do {
            try await api.deleteTrack(trackGUID: trackGUID)
        } catch SourceError.authenticationFailed {
            // 会话失效时服务端没有执行这次删除，重新登录后再发一次。
            try await connect()
            try await api.deleteTrack(trackGUID: trackGUID)
        }
        let suffix = (path as NSString).pathExtension
        try? FileManager.default.removeItem(at: audioCacheDirectory.appendingPathComponent(
            CacheFileNamePolicy.make(path: path, preferredExtension: suffix.isEmpty ? "bin" : suffix)
        ))
        plog("fnMusic track deleted:\(LogRedactionPolicy.digest(trackGUID)) source=\(LogRedactionPolicy.digest(sourceID))")
    }
}

extension FnMusicSource: ServerCatalogChangeDetectingConnector {
    /// The catalogue total from a one-row page. It sees rows arriving or
    /// leaving; an edited tag waits for the next scan.
    func fetchServerCatalogScanStatus(changedSince: Date?) async throws -> ServerCatalogScanStatus {
        try await connect()
        guard let total = try await trackPage(page: 1, size: 1).total else {
            throw SourceError.connectionFailed("fnMusic track list reported no total")
        }
        return ServerCatalogScanStatus(
            isScanning: false,
            itemCount: Int64(total),
            lastCompletedScanAt: nil
        )
    }
}

extension FnMusicSource: CatalogDriftReportingConnector {
    func takeCatalogDriftObservation() -> Bool {
        defer { catalogDriftInLastWalk = false }
        return catalogDriftInLastWalk
    }

    fileprivate func recordCatalogDrift(_ observed: Bool) {
        guard observed else { return }
        catalogDriftInLastWalk = true
        plog("↻ fnMusic: catalogue moved during the walk")
    }
}

extension FnMusicSource: ServerSongSearchingConnector {
    func searchServerSongs(query: String, limit: Int) async throws -> [Song] {
        guard let trimmed = ServerSearchAvailabilityPolicy.normalizedQuery(query) else { return [] }
        let capped = max(1, min(limit, FnMusicPagingPolicy.pageSize))
        try await connect()
        let tracks: [FnMusicTrack]
        do {
            tracks = try await api.searchTracks(query: trimmed, limit: capped)
        } catch SourceError.authenticationFailed {
            try await connect()
            tracks = try await api.searchTracks(query: trimmed, limit: capped)
        }
        var seen = Set<String>()
        let unique = tracks.filter { seen.insert($0.guid).inserted }
        let resolved = (try? await FnMusicCueTrackGroups.resolveSubset(unique, using: libraryClient)) ?? unique
        return resolved.compactMap { $0.makeSong(sourceID: sourceID, albumArtistName: nil) }
    }
}

extension FnMusicSource: ServerSongPathProvidingConnector {
    func fetchServerFilePath(for path: String) async throws -> String? {
        guard let guid = FnMusicAPIProtocol.trackGUID(from: path) else { return nil }
        try await connect()
        do {
            return try await api.trackServerFilePath(guid: guid)
        } catch SourceError.authenticationFailed {
            try await connect()
            return try await api.trackServerFilePath(guid: guid)
        }
    }
}

extension FnMusicSource: ServerCueWindowResolvingConnector {
    func resolveServerCueWindows(for path: String) async throws -> [ResolvedServerCueTrackWindow] {
        guard let guid = FnMusicAPIProtocol.trackGUID(from: path) else { return [] }
        let tracks = try await libraryClient.resolvedCueTracks(forTrackGUID: guid)
        return tracks.compactMap { track in
            guard let start = track.cueStartTime else { return nil }
            return ResolvedServerCueTrackWindow(
                songID: FnMusicCatalogTrack.songID(sourceID: sourceID, guid: track.guid),
                cueStartTime: start,
                cueEndTime: track.cueEndTime
            )
        }
    }
}

extension FnMusicAPI {
    /// 上次启动存下的登录：先在这条线路上读一条曲目确认线路通、令牌仍有效，
    /// 被拒就忘掉它重新登录；连不上原样抛出，双地址切换照旧换下一条线路。
    func accepts(savedToken: String) async throws -> Bool {
        do {
            _ = try await requestJSON(
                method: "GET",
                path: "/track/list",
                queryItems: [
                    URLQueryItem(name: "page", value: "1"),
                    URLQueryItem(name: "size", value: "1"),
                    URLQueryItem(name: "sort", value: "createdAt,asc"),
                ],
                includeCookie: false,
                cookieToken: savedToken
            )
            return true
        } catch SourceError.authenticationFailed {
            return false
        }
    }
}
