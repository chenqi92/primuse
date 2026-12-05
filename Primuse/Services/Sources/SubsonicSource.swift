import CryptoKit
import Foundation
import PrimuseKit

/// Subsonic / OpenSubsonic 服务端曲库源。首个验证对象是 Navidrome, 但只用
/// 通用 Subsonic API, 因此同样适用于 Airsonic / Gonic / Ampache 等。
/// Navidrome 0.64+ 的听歌历史另用其 native API; 其他服务不请求该接口。
///
/// 与 NAS / 文件源不同, 它不浏览目录树而是"全库扫描": 服务端直接给出
/// title / artist / album / duration / cover, 绕开本地读文件头回填。
///
/// 播放策略(智能混合):
/// - 本地能解码的格式 → `stream?format=raw` 原文件, 走已知大小的 HTTP Range
///   稀疏缓存(边下边播, 播完整曲落盘, 与离线下载一致)。
/// - 本地解不了的格式(主要 WMA) → 服务端转码 mp3 渐进流, 不做持久缓存。
///
/// 普通曲目下载取 `download` 原文件;STRM 通过 `stream` 取实际媒体。
actor SubsonicSource: RefreshingMetadataSongConnector, ServerScrobblingConnector, ServerLyricsConnector,
    ServerCollectionFavoriteConnector,
    NetworkAdaptiveTranscodingConnector, TemporaryAudioProcessingConnector,
    ServerCatalogChangeDetectingConnector, ServerCatalogScanRequestingConnector,
    ResumablePagedSongCatalogConnector, ServerCatalogEnrichingConnector,
    ServerPlaylistConnector, ServerPlaylistRemovingConnector, ServerPlaylistReorderingConnector,
    ServerPlaylistCreatingConnector, ServerPlaylistDescriptionConnector,
    ServerMediaSharingConnector, ServerFavoriteConnector, ServerRadioConnector, ServerSimilarSongsConnector,
    ServerListeningStatsConnector, ServerRatingConnector, MediaServerWritebackConnector,
    ServerLibraryListingConnector {
    let sourceID: String

    private let sourceType: MusicSourceType
    private let baseURL: URL          // 形如 https://host:4533 (+ basePath), 不含 /rest
    private let username: String
    private let webPassword: String
    private let alternateTLSValidationHostname: String?
    private let salt: String
    private let token: String         // md5(password + salt)
    private let apiVersion: String
    private let encodedPassword: String
    private var usesEncodedPassword: Bool
    private let session: URLSession
    private let mediaSession: URLSession
    private var mediaTransportGeneration: UInt64 = 0
    private var resolvedMediaCacheURLs: [String: URL] = [:]
    /// 这台服务器拒绝过 `download`(管理员关了下载)。连接器存活期间整首原文件直接走
    /// `stream?format=raw`, 不再每首先撞一次拒绝。
    private var downloadEndpointRejected = false
    private let cacheDirectory: URL
    private let mirrorsStarredSongsAsPlaylist: Bool

    private var isConnected = false
    /// Route generation on which the session was last proven.
    private var verifiedRouteGeneration: UInt64?
    /// 服务端类型与 OpenSubsonic 能力 —— 从 ping 响应读。决定歌词走 OpenSubsonic
    /// `getLyricsBySongId`(Navidrome/Gonic)还是老 `getLyrics`(Airsonic 等非 OpenSubsonic)。
    private var serverType: String?
    private var isOpenSubsonic = false
    /// Navidrome 网页接口的会话(管理员管用户用)。只在内存里,连接器换掉就没了。
    private var navidromeAdminSession: NavidromeAdmin.Session?
    /// Set by `scanSongs` when the catalogue moved while it was being paged.
    private var catalogDriftInLastWalk = false
    /// 走查读到的每首歌的 `userRating`(Navidrome 对未评分的歌省略这一项,按 0 记)。
    private var observedServerRatings: [String: Int] = [:]
    /// 走查读到的每首歌所属的服务端专辑(歌曲 id → 专辑 id),给专辑评分对号用。
    private var observedSongAlbumIDs: [String: String] = [:]
    private var observedAlbumIDPool: [String: String] = [:]
    private let ownsSession: Bool
    /// 用户在源设置里选了「不同步」的库(只对按库组织的 Navidrome 有意义)。
    private let excludedLibraryIDs: Set<String>
    /// 这一轮走查的库范围:读哪几个库、每张专辑在哪个库。每轮从头走时重取。
    private var libraryScope: LibraryScope?
    /// 上一次走查读过的库;扫描收尾时取走(`ServerLibraryListingConnector`)。
    private var observedLibraries: [ServerLibraryDescriptor]?
    private let albumCatalogStore: SubsonicAlbumCatalogStore?
    private var catalogScanID: UUID?
    private var catalogRevision: String?
    private var catalogPreparationID = UUID()
    private var albumMetadataTask: Task<Void, Error>?
    private var albumMetadataProgress: (@Sendable (Int) async -> Void)?
    private var catalogAlbums: [String: ServerCatalogAlbumMetadata] = [:]
    private var provisionalAlbumArtists: [String: String] = [:]
    private var overlappingAlbumLibraries = false
    private var legacyAlbumSearchScopes = Set<String>()
    private var usesLegacyAlbumWalk = false
    private var prefetchedSongPage: (path: String, offset: Int, size: Int, task: Task<[SubsonicChild], Error>)?
    private var songSearchRequestPageSizeLimit: Int?

    private struct LibraryScope {
        /// nil = 不带 `musicFolderId`(读全部);空数组 = 全排除了。
        var includedLibraryIDs: [String]?
        /// 只有一个库时每首歌都在它里面,不必列专辑。
        var soleLibraryID: String?
        var libraryIDsByAlbumID: [String: String]

        func libraryID(forAlbumID albumID: String?) -> String? {
            if let soleLibraryID { return soleLibraryID }
            guard let albumID, !albumID.isEmpty else { return nil }
            return libraryIDsByAlbumID[albumID]
        }
    }

    /// Airsonic Advanced 目前只接受 1.15.0，对更高版本会返回错误 30。
    /// 其他实现保持 1.16.1；OpenSubsonic 扩展能力仍由 ping 响应单独探测。
    private static let defaultAPIVersion = "1.16.1"
    private static let airsonicAPIVersion = "1.15.0"
    private static let clientName = "Primuse"
    private static let pageSize = SubsonicCatalogPagingPolicy.pageSize
    /// 打过分的专辑最多翻这么多页(每页 `pageSize` 张)。
    private static let maximumRatedAlbumPages = 200
    /// 本地解不了的格式(WMA)转码 mp3 的目标码率 kbps。
    /// `SourceManager` 要用它给这类歌恒定一个转码计划, 所以不是 private。
    static let transcodeBitRate = 320
    private static let catalogSnapshotMaximumAttempts = 2

    func fetchServerCatalogScanStatus(changedSince: Date?) async throws -> ServerCatalogScanStatus {
        let container: ScanStatusContainer = try await requestJSON("getScanStatus")
        try Self.rejectFailedServerScan(container.scanStatus)
        return Self.scanStatus(from: container)
    }

    func requestServerCatalogScan() async throws -> ServerCatalogScanRequestResult {
        try await connect()
        do {
            let container: ScanStatusContainer = try await responseJSON(
                "startScan",
                query: [URLQueryItem(name: "fullScan", value: "true")]
            )
            guard container.status == "ok" else {
                if container.error?.code == 50 {
                    return .permissionDenied
                }
                if Self.isServerScanAPIUnavailable(container.error?.message ?? "") {
                    return .unsupported
                }
                throw Self.error(from: container.error)
            }
            return .accepted(Self.scanStatus(from: container))
        } catch let statusError as SubsonicHTTPStatusError {
            switch statusError.statusCode {
            case 403:
                return .permissionDenied
            case 404, 405, 410, 501:
                return .unsupported
            case 401:
                throw SourceError.authenticationFailed
            default:
                throw SourceError.connectionFailed("HTTP \(statusError.statusCode)")
            }
        } catch let sourceError as SourceError {
            if case .connectionFailed(let detail) = sourceError,
               Self.isServerScanAPIUnavailable(detail) {
                return .unsupported
            }
            throw sourceError
        }
    }

    func stableSongCatalogRevision() async throws -> String? {
        try await connect()
        guard SubsonicCatalogPagingPolicy.shouldUseDirectSongSearch(
            isOpenSubsonic: isOpenSubsonic,
            serverType: serverType
        ) else {
            throw PagedSongCatalogError.unavailable
        }
        let container: ScanStatusContainer
        do {
            container = try await responseJSON("getScanStatus")
        } catch let statusError as SubsonicHTTPStatusError {
            switch statusError.statusCode {
            case 403, 404, 405, 410, 501:
                throw PagedSongCatalogError.unavailable
            case 401:
                throw SourceError.authenticationFailed
            default:
                throw SourceError.connectionFailed("HTTP \(statusError.statusCode)")
            }
        }
        guard container.status == "ok" else {
            if container.error?.code == 50
                || Self.isDirectCatalogUnavailable(container.error?.message ?? "") {
                throw PagedSongCatalogError.unavailable
            }
            throw Self.error(from: container.error)
        }
        guard container.scanStatus?.scanning != true else {
            throw PagedSongCatalogError.serverScanInProgress
        }
        try Self.rejectFailedServerScan(container.scanStatus)
        let lastScan = container.scanStatus?.lastScan ?? ""
        let count = container.scanStatus?.count.map(String.init) ?? ""
        guard !lastScan.isEmpty else { return nil }
        return "\(lastScan)|\(count)"
    }

    func songCatalogPage(from path: String, offset: Int) async throws -> PagedSongCatalogPage {
        let pageSize = try await preferredSongCatalogPageSize()
        return try await songCatalogPage(from: path, offset: offset, pageSize: pageSize)
    }

    func preferredSongCatalogPageSize() async throws -> Int {
        try await connect()
        return SubsonicCatalogPagingPolicy.songPageSize(serverType: serverType)
    }

    func songCatalogPage(from path: String, offset: Int, pageSize: Int) async throws -> PagedSongCatalogPage {
        try await connect()
        guard offset >= 0, SubsonicCatalogPagingPolicy.supportedSongPageSizes.contains(pageSize) else {
            throw PagedSongCatalogError.snapshotChangedDuringPagination
        }
        guard SubsonicCatalogPagingPolicy.shouldUseDirectSongSearch(
            isOpenSubsonic: isOpenSubsonic,
            serverType: serverType
        ) else {
            throw PagedSongCatalogError.unavailable
        }

        // A scan owns its library scope through terminal verification.
        try await ensureCatalogPreparation()
        try Task.checkCancellation()
        let children: [SubsonicChild]
        do {
            children = try await catalogSongPage(offset: offset, path: path, pageSize: pageSize)
        } catch SubsonicCompatibilityError.directCatalogUnavailable {
            throw PagedSongCatalogError.unavailable
        }
        let songs = children.compactMap { child -> ConnectorScannedSong? in
            guard child.isVideo != true else { return nil }
            let song = buildSong(from: child, recordsCatalogObservation: true)
            return ConnectorScannedSong(
                song: song,
                displayName: child.title ?? song.title,
                titleMetadataInspected: ServerCatalogMetadataInspectionPolicy.hasUsableTitle(child.title),
                folderLocation: libraryFolderLocation(for: child)
            )
        }
        return PagedSongCatalogPage(
            songs: songs,
            itemIDs: children.map(\.id),
            nextOffset: SubsonicCatalogPagingPolicy.nextOffset(
                currentOffset: offset,
                receivedCount: children.count,
                pageSize: pageSize,
                continuesAfterShortPage: true
            )
        )
    }

    init(
        sourceID: String,
        sourceType: MusicSourceType,
        host: String,
        port: Int?,
        useSsl: Bool,
        basePath: String?,
        username: String,
        password: String,
        alternateTLSValidationHostname: String? = nil,
        excludedLibraryIDs: Set<String> = [],
        session: URLSession? = nil,
        albumCatalogStore: SubsonicAlbumCatalogStore? = SubsonicAlbumCatalogStore.shared
    ) {
        self.sourceID = sourceID
        self.albumCatalogStore = albumCatalogStore
        self.sourceType = sourceType
        self.excludedLibraryIDs = excludedLibraryIDs
        self.baseURL = Self.makeBaseURL(host: host, port: port, useSsl: useSsl, basePath: basePath)
        self.username = username
        self.webPassword = password
        self.alternateTLSValidationHostname = alternateTLSValidationHostname
        self.apiVersion = sourceType == .airsonic
            ? Self.airsonicAPIVersion
            : Self.defaultAPIVersion
        // Airsonic Advanced 的新密码存储不支持 Subsonic 的 MD5 token 校验，
        // 但仍支持规范中的 `p=enc:<UTF-8 hex>` 形式。
        self.encodedPassword = Self.hexEncoded(password)
        self.usesEncodedPassword = sourceType == .airsonic
        self.mirrorsStarredSongsAsPlaylist = sourceType == .airsonic || sourceType == .gonic
        let salt = Self.randomSalt()
        self.salt = salt
        self.token = Self.md5Hex(password + salt)

        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            self.ownsSession = true
            let configuration = URLSessionConfiguration.default
            // Matches WebDAV / Synology / S3: catalogue pages contain bounded JSON
            // and a full walk is one request per page, which needs more than a
            // LAN-sized budget over the public internet.
            configuration.timeoutIntervalForRequest = 60
            configuration.timeoutIntervalForResource = 600
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.httpAdditionalHeaders = ["User-Agent": "Primuse/1.0"]
            // 家用 Navidrome 常用自签 HTTPS, 复用全局 SmartSSLDelegate 放行受信任证书。
            self.session = URLSession(
                configuration: configuration,
                delegate: SmartSSLDelegate(
                    redirectPolicy: .sameEndpoint,
                    alternateServerTrustHostname: alternateTLSValidationHostname,
                    alternateServerTrustEndpoint: NetworkEndpointIdentity(
                        scheme: useSsl ? "https" : "http",
                        host: host,
                        port: port
                    )
                ),
                delegateQueue: nil
            )
        }

        let mediaConfiguration = self.session.configuration
        mediaConfiguration.urlCache = nil
        mediaConfiguration.requestCachePolicy = .reloadIgnoringLocalCacheData
        mediaConfiguration.httpShouldSetCookies = false
        mediaConfiguration.httpCookieStorage = nil
        mediaConfiguration.urlCredentialStorage = nil
        mediaConfiguration.httpAdditionalHeaders = ["User-Agent": "Primuse/1.0"]
        self.mediaSession = URLSession(
            configuration: mediaConfiguration,
            delegate: MediaHTTPRedirectSessionDelegate(trust: SmartSSLDelegate(
                redirectPolicy: .sameEndpoint,
                alternateServerTrustHostname: alternateTLSValidationHostname,
                alternateServerTrustEndpoint: NetworkEndpointIdentity(url: self.baseURL)
            )),
            delegateQueue: nil
        )

        let cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("primuse_subsonic_cache_\(sourceID)")
            .appendingPathComponent(
                MusicSourceSecurityRevision.cacheNamespace(for: sourceID)
            )
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        self.cacheDirectory = cacheDirectory
    }

    // MARK: - Connection

    func connect() async throws {
        let routeGeneration = await SourceConnectionRuntime.shared.routeGeneration()
        if isConnected {
            guard SourceSessionRouteValidation.needsRevalidation(
                verifiedGeneration: verifiedRouteGeneration,
                currentGeneration: routeGeneration
            ) else { return }
            // The network changed under a live session: prove this route
            // with one ping before the router trusts it again.
            let _: PingContainer = try await requestJSON("ping")
            verifiedRouteGeneration = routeGeneration
            return
        }
        guard username.isEmpty == false else { throw SourceError.authenticationFailed }
        // requestJSON 已统一校验 envelope status, status != "ok"(含认证 error 40/41)直接抛错。
        let ping: PingContainer
        do {
            ping = try await requestJSON("ping")
        } catch SubsonicCompatibilityError.tokenAuthenticationUnsupported {
            usesEncodedPassword = true
            ping = try await requestJSON("ping")
        }
        serverType = ping.type
        isOpenSubsonic = ping.openSubsonic ?? false
        formPostSupport = nil
        isConnected = true
        verifiedRouteGeneration = routeGeneration
    }

    func disconnect() async {
        mediaTransportGeneration &+= 1
        if let scanID = catalogScanID { await endCatalogEnrichment(scanID: scanID) }
        clearCatalogObservations()
        isConnected = false
    }

    private func clearCatalogObservations() {
        observedServerRatings.removeAll(keepingCapacity: false)
        observedSongAlbumIDs.removeAll(keepingCapacity: false)
        observedAlbumIDPool.removeAll(keepingCapacity: false)
    }

    deinit {
        albumMetadataTask?.cancel()
        prefetchedSongPage?.task.cancel()
        if ownsSession { session.invalidateAndCancel() }
        mediaSession.invalidateAndCancel()
    }

    // MARK: - Library listing / scanning

    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        // 全库源不浏览目录树, 扫描走 scanSongs("/")。这里只服务于"连接体检"的
        // 可见性检查: 尽量返回顶层音乐文件夹(getMusicFolders)。getMusicFolders
        // 失败/形状异常时不抛错 —— 否则体检会把它当作阻断性失败而中止扫描;
        // 连接已 ping 通, 退回一个代表整库的合成根即可让体检如实通过。
        try await connect()
        if let container: MusicFoldersContainer = try? await requestJSON("getMusicFolders"),
           let folders = container.musicFolders?.musicFolder, !folders.isEmpty {
            return folders.map { folder in
                RemoteFileItem(
                    name: folder.name ?? "Music",
                    path: "/folders/\(folder.id)",
                    isDirectory: true,
                    size: 0,
                    modifiedDate: nil
                )
            }
        }
        return [RemoteFileItem(name: "Library", path: "/", isDirectory: true, size: 0, modifiedDate: nil)]
    }

    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        let stream = try await scanSongs(from: path)
        return AsyncThrowingStream { continuation in
            let producer = Task {
                do {
                    for try await scanned in stream {
                        continuation.yield(
                            RemoteFileItem(
                                name: scanned.displayName,
                                path: scanned.song.filePath,
                                isDirectory: false,
                                size: scanned.song.fileSize,
                                modifiedDate: scanned.song.lastModified
                            )
                        )
                    }
                    continuation.finish()
                } catch {
                    Task.isCancelled ? continuation.finish() : continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in producer.cancel() }
        }
    }

    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        try await connect()
        try await ensureCatalogPreparation()
        let scanID = catalogScanID
        return AsyncThrowingStream { continuation in
            let producer = Task {
                do {
                    // OpenSubsonic defines an empty search3 query as the direct
                    // full-media enumeration path for offline sync. Navidrome
                    // implements it, reducing an N+1 album walk to one request
                    // per song page. Each duplicate-free page becomes a safe,
                    // merge-only preview; only the fully validated walk can
                    // complete the source snapshot.
                    if SubsonicCatalogPagingPolicy.shouldUseDirectSongSearch(
                        isOpenSubsonic: isOpenSubsonic,
                        serverType: serverType
                    ) {
                        let catalog: [SubsonicChild]?
                        do {
                            catalog = try await fetchStableSearch3Catalog(
                                path: path,
                                toleratesDriftOnLastAttempt: true,
                                retainingSongs: false,
                                usesScanPrefetch: true,
                                onValidatedPage: { page in
                                    try yieldSearch3Catalog(page, continuation: continuation)
                                }
                            )
                        } catch SubsonicCompatibilityError.directCatalogUnavailable {
                            try Task.checkCancellation()
                            plog("⚠️ Subsonic direct catalog unavailable; falling back to album walk")
                            catalog = nil
                        } catch {
                            throw error
                        }

                        if catalog != nil {
                            continuation.finish()
                            return
                        }
                    }

                    usesLegacyAlbumWalk = true
                    var offset = 0
                    var seenAlbumIDs = Set<String>()
                    var seenSongIDs = Set<String>()
                    // 逐页拉专辑列表, 再对每个专辑取曲目(getAlbum 自带完整 Child 元数据)。
                    while true {
                        try Task.checkCancellation()
                        if libraryScope?.includedLibraryIDs?.isEmpty == true { break }
                        let listContainer: AlbumListContainer = try await requestJSON(
                            "getAlbumList2",
                            query: [
                                URLQueryItem(name: "type", value: "alphabeticalByName"),
                                URLQueryItem(name: "size", value: String(Self.pageSize)),
                                URLQueryItem(name: "offset", value: String(offset))
                            ] + (libraryScope?.includedLibraryIDs ?? []).map {
                                URLQueryItem(name: "musicFolderId", value: $0)
                            }
                        )
                        guard let albumList = listContainer.albumList2 else {
                            throw SourceError.connectionFailed("Subsonic getAlbumList2 response is missing albumList2")
                        }
                        let albums = albumList.album ?? []
                        if albums.isEmpty { break }

                        let newAlbums = albums.filter { seenAlbumIDs.insert($0.id).inserted }
                        guard !newAlbums.isEmpty else {
                            throw SourceError.connectionFailed("Subsonic album pagination made no progress")
                        }
                        if newAlbums.count != albums.count {
                            // An album added ahead of the cursor pushed one
                            // already read into this page.
                            catalogDriftInLastWalk = true
                        }
                        guard SubsonicCatalogPagingPolicy.isWithinAlbumLimit(seenAlbumIDs.count) else {
                            throw SourceError.connectionFailed("Subsonic album catalog exceeded the safety limit")
                        }

                        let batchSize = SubsonicCatalogPagingPolicy.legacyAlbumConcurrency
                        for start in stride(from: 0, to: newAlbums.count, by: batchSize) {
                            let end = min(start + batchSize, newAlbums.count)
                            let albumResults = try await fetchLegacyAlbums(
                                Array(newAlbums[start..<end])
                            )
                            for result in albumResults {
                                for child in result.songs where child.isVideo != true {
                                    try Task.checkCancellation()
                                    guard seenSongIDs.insert(child.id).inserted else { continue }
                                    guard SubsonicCatalogPagingPolicy.isWithinSongLimit(seenSongIDs.count) else {
                                        throw SourceError.connectionFailed("Subsonic song catalog exceeded the safety limit")
                                    }
                                    let song = buildSong(
                                        from: child,
                                        album: result.album,
                                        recordsCatalogObservation: true
                                    )
                                    continuation.yield(
                                        ConnectorScannedSong(
                                            song: song,
                                            displayName: child.title ?? song.title,
                                            titleMetadataInspected: ServerCatalogMetadataInspectionPolicy.hasUsableTitle(
                                                child.title
                                            ),
                                            folderLocation: libraryFolderLocation(
                                                for: child,
                                                album: result.album
                                            )
                                        )
                                    )
                                }
                            }
                        }

                        offset += albums.count
                    }
                    continuation.finish()
                } catch {
                    if let scanID { await endCatalogEnrichment(scanID: scanID) }
                    clearCatalogObservations()
                    Task.isCancelled ? continuation.finish() : continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable termination in
                producer.cancel()
                if case .cancelled = termination {
                    Task {
                        if let scanID { await self.endCatalogEnrichment(scanID: scanID) }
                        await self.clearCatalogObservations()
                    }
                }
            }
        }
    }

    private struct StatsEventSongMetadata {
        let title: String?
        let artist: String?
        let album: String?
        let content: ServerListeningContent
    }

    private struct ResolvedSongIdentity {
        let id: String
        let relativePath: String
        let format: AudioFormat
        let genre: String?
    }

    private func resolvedSongIdentity(for child: SubsonicChild) -> ResolvedSongIdentity {
        let suffix = (child.suffix ?? (child.path.map { ($0 as NSString).pathExtension }) ?? "mp3").lowercased()
        let format = AudioFormat.from(fileExtension: suffix) ?? .mp3
        let relativePath = "/songs/\(child.id).\(suffix.isEmpty ? "mp3" : suffix)"
        let genre = child.genres?.genre(fallback: child.genre) ?? child.genre
        return ResolvedSongIdentity(
            id: Self.hash("\(sourceID):\(relativePath)"),
            relativePath: relativePath,
            format: format,
            genre: genre
        )
    }

    private func statsContent(for child: SubsonicChild) -> ServerListeningContent {
        let identity = resolvedSongIdentity(for: child)
        return ServerListeningContent(
            songID: identity.id,
            filePath: identity.relativePath,
            genre: identity.genre
        )
    }

    func fetchServerListeningStats() async throws -> ServerListeningStatsPayload {
        try await connect()
        let history = try await fetchNavidromeListeningHistoryIfAvailable()
        let referencedEventIDs = Set(history?.entries.map(\.mediaFileId) ?? [])
        var playedTracks: [ServerListeningTrackAggregate] = []
        var eventMetadataByID: [String: StatsEventSongMetadata] = [:]
        eventMetadataByID.reserveCapacity(referencedEventIDs.count)

        try await streamCompleteStatsCatalog(
            resetAttempt: {
                playedTracks.removeAll(keepingCapacity: false)
                eventMetadataByID.removeAll(keepingCapacity: true)
            },
            onPage: { page in
                for child in page {
                    let playCount = child.playCount ?? 0
                    let isReferencedByEvent = referencedEventIDs.contains(child.id)
                    guard playCount > 0 || isReferencedByEvent else { continue }
                    let content = statsContent(for: child)
                    let resolvedArtist = child.artist ?? child.displayArtist
                    if playCount > 0 {
                        playedTracks.append(
                            ServerListeningTrackAggregate(
                                remoteTrackID: child.id,
                                title: child.title ?? child.id,
                                artist: resolvedArtist,
                                album: child.album,
                                playCount: playCount,
                                lastPlayedAt: child.played.flatMap(Self.parseDate),
                                content: content
                            )
                        )
                    }
                    if isReferencedByEvent {
                        eventMetadataByID[child.id] = StatsEventSongMetadata(
                            title: child.title,
                            artist: resolvedArtist,
                            album: child.album,
                            content: content
                        )
                    }
                }
            }
        )

        if let history {
            return ServerListeningStatsPayload(
                accountFingerprint: ServerListeningStatsFingerprint.account(
                    service: "navidrome",
                    endpoint: baseURL.absoluteString,
                    accountIdentifier: history.accountID
                ),
                temporalDetail: .events,
                events: history.entries.map { entry in
                    let song = eventMetadataByID[entry.mediaFileId]
                    return ServerListeningEvent(
                        id: String(entry.id),
                        remoteTrackID: entry.mediaFileId,
                        title: song?.title ?? entry.mediaFileId,
                        artist: song?.artist,
                        album: song?.album,
                        playedAt: Date(timeIntervalSince1970: TimeInterval(entry.submissionTime)),
                        content: song?.content
                    )
                },
                allTimePlayCount: playedTracks.reduce(0) { $0 + $1.playCount },
                cumulativeTracks: playedTracks
            )
        }
        let payload = ServerListeningStatsPayload(
            accountFingerprint: ServerListeningStatsFingerprint.account(
                service: sourceType.rawValue,
                endpoint: baseURL.absoluteString,
                accountIdentifier: username
            ),
            temporalDetail: .aggregate,
            tracks: playedTracks
        )
        guard payload.isStructurallyValid else {
            throw ServerListeningStatsConnectorError.invalidSnapshot
        }
        return payload
    }

    /// 先用缓存的会话,令牌过期(401)就重新登录一次再做。
    private func withNavidromeAdmin<T>(
        _ body: (inout NavidromeAdmin.Session, URL, NavidromeAdmin.RequestDataLoader) async throws -> T
    ) async throws -> T {
        try await connect()
        guard serverType?.lowercased() == "navidrome" else { throw NavidromeAdmin.Failure.unavailable }
        let load: NavidromeAdmin.RequestDataLoader = { [session] request in
            try await TrustedHTTPTransport.data(for: request, session: session)
        }
        let hadCachedSession = navidromeAdminSession != nil
        for attempt in 0..<2 {
            var current: NavidromeAdmin.Session
            if attempt == 0, let cached = navidromeAdminSession {
                current = cached
            } else {
                current = try await NavidromeAdmin.login(
                    baseURL: baseURL, username: username, password: webPassword, load: load
                )
            }
            do {
                let result = try await body(&current, baseURL, load)
                navidromeAdminSession = current
                return result
            } catch NavidromeAdmin.Failure.authenticationFailed where attempt == 0 && hadCachedSession {
                navidromeAdminSession = nil
            }
        }
        throw NavidromeAdmin.Failure.authenticationFailed
    }

    private func fetchNavidromeListeningHistoryIfAvailable() async throws -> NavidromeListeningHistory.Snapshot? {
        guard serverType?.lowercased() == "navidrome",
              sourceType.serverListeningStatsCapability == .eventHistoryWithAggregateFallback else {
            return nil
        }
        do {
            return try await NavidromeListeningHistory.fetch(
                baseURL: baseURL,
                username: username,
                password: webPassword
            ) { [session] request in
                try await TrustedHTTPTransport.data(for: request, session: session)
            }
        } catch let failure as NavidromeListeningHistory.Failure {
            switch failure {
            case .unavailable:
                return nil
            case .accountMismatch:
                throw ServerListeningStatsConnectorError.accountAmbiguous
            case .invalidResponse:
                throw ServerListeningStatsConnectorError.invalidSnapshot
            case .historyChanged:
                throw ServerListeningStatsConnectorError.historyChangedDuringPagination
            case .httpStatus(let status):
                if status == 401 || status == 403 { throw SourceError.authenticationFailed }
                throw SourceError.connectionFailed("HTTP \(status)")
            }
        }
    }

    // MARK: - Public media sharing

    func serverMediaSharingAvailability() async throws -> ServerMediaSharingAvailability {
        try Task.checkCancellation()
        try await connect()
        do {
            let container: EmptyContainer = try await responseJSON("getShares")
            try Task.checkCancellation()
            return try Self.mediaSharingAvailability(
                status: container.status,
                error: container.error
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch let statusError as SubsonicHTTPStatusError {
            return try Self.mediaSharingAvailability(httpStatus: statusError.statusCode)
        }
    }

    func createServerMediaShare(
        _ request: ServerMediaShareRequest
    ) async throws -> ServerMediaShare {
        let query = try OpenSubsonicMediaShareCodec.queryItems(for: request)
        try Task.checkCancellation()
        try await connect()
        do {
            let container: MediaSharesContainer = try await responseJSON(
                "createShare",
                query: query
            )
            switch try Self.mediaSharingAvailability(
                status: container.status,
                error: container.error
            ) {
            case .available:
                guard let share = container.shares?.values.first else {
                    throw ServerMediaSharingError.malformedResponse
                }
                return share
            case .unsupported:
                throw ServerMediaSharingError.unsupported
            case .permissionDenied:
                throw ServerMediaSharingError.permissionDenied
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch let statusError as SubsonicHTTPStatusError {
            switch try Self.mediaSharingAvailability(httpStatus: statusError.statusCode) {
            case .available:
                throw ServerMediaSharingError.malformedResponse
            case .unsupported:
                throw ServerMediaSharingError.unsupported
            case .permissionDenied:
                throw ServerMediaSharingError.permissionDenied
            }
        } catch let sharingError as ServerMediaSharingError {
            throw sharingError
        } catch let decodingError as DecodingError {
            if let sharingError = OpenSubsonicMediaShareCodec.mediaSharingError(
                from: decodingError
            ) {
                throw sharingError
            }
            throw ServerMediaSharingError.malformedResponse
        }
    }

    /// Statistics are published only after the complete catalogue has been read.
    /// This deliberately does not consume `scanSongs`, whose legacy path streams rows
    /// before the final page and therefore cannot provide an atomic server snapshot.
    private func streamCompleteStatsCatalog(
        resetAttempt: () -> Void,
        onPage: ([SubsonicChild]) throws -> Void
    ) async throws {
        if SubsonicCatalogPagingPolicy.shouldUseDirectSongSearch(
            isOpenSubsonic: isOpenSubsonic,
            serverType: serverType
        ) {
            do {
                if try await fetchStableSearch3Catalog(
                    path: "/",
                    retainingSongs: false,
                    usesScanPrefetch: false,
                    resetAttempt: resetAttempt,
                    onValidatedPage: onPage
                ) != nil {
                    return
                }
            } catch SubsonicCompatibilityError.directCatalogUnavailable {
                try Task.checkCancellation()
            }
        }

        resetAttempt()
        var offset = 0
        var seenAlbumIDs = Set<String>()
        var seenSongIDs = Set<String>()
        while true {
            try Task.checkCancellation()
            let listContainer: AlbumListContainer = try await requestJSON(
                "getAlbumList2",
                query: [
                    URLQueryItem(name: "type", value: "alphabeticalByName"),
                    URLQueryItem(name: "size", value: String(Self.pageSize)),
                    URLQueryItem(name: "offset", value: String(offset)),
                ]
            )
            guard let albumList = listContainer.albumList2 else {
                throw ServerListeningStatsConnectorError.invalidSnapshot
            }
            let albums = albumList.album ?? []
            if albums.isEmpty { break }
            let newAlbums = albums.filter { seenAlbumIDs.insert($0.id).inserted }
            if newAlbums.count != albums.count {
                throw ServerListeningStatsConnectorError.historyChangedDuringPagination
            }
            guard SubsonicCatalogPagingPolicy.isWithinAlbumLimit(seenAlbumIDs.count) else {
                throw ServerListeningStatsConnectorError.invalidSnapshot
            }

            var pageSongs: [SubsonicChild] = []
            for result in try await fetchLegacyAlbums(newAlbums) {
                for child in result.songs where child.isVideo != true {
                    try Task.checkCancellation()
                    guard seenSongIDs.insert(child.id).inserted else { continue }
                    guard SubsonicCatalogPagingPolicy.isWithinSongLimit(seenSongIDs.count) else {
                        throw ServerListeningStatsConnectorError.invalidSnapshot
                    }
                    pageSongs.append(child)
                }
            }
            if !pageSongs.isEmpty {
                try onPage(pageSongs)
            }
            offset += albums.count
        }
    }

    private func search3SongPage(offset: Int, path: String, pageSize: Int? = nil) async throws -> [SubsonicChild] {
        let width = pageSize ?? SubsonicCatalogPagingPolicy.songPageSize(serverType: serverType)
        if songSearchRequestPageSizeLimit == nil || width <= SubsonicCatalogPagingPolicy.pageSize {
            do {
                return try await requestSearch3Songs(offset: offset, path: path, pageSize: width)
            } catch let error as URLError where error.code == .timedOut && width > SubsonicCatalogPagingPolicy.pageSize {
                try Task.checkCancellation()
                songSearchRequestPageSizeLimit = SubsonicCatalogPagingPolicy.pageSize
                plog("Subsonic song page timed out; using smaller requests source=\(sourceID.prefix(8)) offset=\(offset) size=\(SubsonicCatalogPagingPolicy.pageSize)")
            }
        }
        // Keep the logical page boundaries and first-page receipt unchanged,
        // including when a later launch resumes with the original page width.
        var children: [SubsonicChild] = []
        while children.count < width {
            try Task.checkCancellation()
            let requestSize = min(songSearchRequestPageSizeLimit ?? width, width - children.count)
            let chunk = try await requestSearch3Songs(
                offset: offset + children.count, path: path, pageSize: requestSize
            )
            guard chunk.count <= requestSize else { throw PagedSongCatalogError.snapshotChangedDuringPagination }
            guard !chunk.isEmpty else { break }
            children += chunk
        }
        return children
    }

    private func requestSearch3Songs(offset: Int, path: String, pageSize: Int) async throws -> [SubsonicChild] {
        let includedLibraryIDs = libraryScope?.includedLibraryIDs
        if includedLibraryIDs?.isEmpty == true { return [] }
        do {
            let container: Search3Container = try await requestJSON(
                "search3",
                query: SubsonicCatalogPagingPolicy.search3QueryItems(
                    songOffset: offset,
                    musicFolderID: musicFolderID(from: path),
                    musicFolderIDs: includedLibraryIDs ?? [],
                    pageSize: pageSize
                )
            )
            guard let result = container.searchResult3 else {
                throw SubsonicCompatibilityError.directCatalogUnavailable
            }
            return result.song ?? []
        } catch let failure as HTTPResponseFailure where [404, 405, 410, 501].contains(failure.statusCode) {
            throw SubsonicCompatibilityError.directCatalogUnavailable
        } catch let SourceError.connectionFailed(message) where Self.isDirectCatalogUnavailable(message) {
            throw SubsonicCompatibilityError.directCatalogUnavailable
        }
    }

    private func fetchLegacyAlbums(_ albums: [AlbumSummary]) async throws -> [LegacyAlbumResult] {
        guard !albums.isEmpty else { return [] }
        return try await withThrowingTaskGroup(of: LegacyAlbumResult.self) { group in
            let initialCount = min(SubsonicCatalogPagingPolicy.legacyAlbumConcurrency, albums.count)
            for index in 0..<initialCount {
                let album = albums[index]
                group.addTask { [self] in
                    try await fetchLegacyAlbum(album, index: index)
                }
            }

            var nextIndex = initialCount
            var results: [LegacyAlbumResult] = []
            results.reserveCapacity(albums.count)
            while let result = try await group.next() {
                results.append(result)
                if nextIndex < albums.count {
                    let index = nextIndex
                    let album = albums[index]
                    nextIndex += 1
                    group.addTask { [self] in
                        try await fetchLegacyAlbum(album, index: index)
                    }
                }
            }
            return results.sorted { $0.index < $1.index }
        }
    }

    private func fetchLegacyAlbum(_ album: AlbumSummary, index: Int) async throws -> LegacyAlbumResult {
        let container: AlbumContainer = try await requestJSON(
            "getAlbum",
            query: [URLQueryItem(name: "id", value: album.id)]
        )
        guard let albumWithSongs = container.album else {
            throw SourceError.connectionFailed("Subsonic getAlbum response is missing album")
        }
        if let returnedID = albumWithSongs.id, returnedID != album.id {
            throw SourceError.connectionFailed("Subsonic getAlbum returned a different album")
        }
        // A partial album must not complete a scan and authorize removal of
        // the missing songs. An omitted song array is valid only for an
        // explicitly empty album.
        guard let songs = albumWithSongs.song ?? (albumWithSongs.songCount == 0 ? [] : nil),
              songs.allSatisfy({ !$0.id.isEmpty }),
              Set(songs.map(\.id)).count == songs.count,
              albumWithSongs.songCount.map({ $0 == songs.count }) ?? true else {
            throw SourceError.connectionFailed("Subsonic getAlbum returned an incomplete song list")
        }
        var summary = album
        if albumWithSongs.releaseTypes?.value != nil { summary.releaseTypes = albumWithSongs.releaseTypes }
        if albumWithSongs.version?.value != nil { summary.version = albumWithSongs.version }
        if let artists = albumWithSongs.artists, !artists.isEmpty { summary.artists = artists }
        return LegacyAlbumResult(index: index, album: summary, songs: songs)
    }

    /// `toleratesDriftOnLastAttempt` lets a scan finish on a server that keeps
    /// changing: the final attempt skips rows it already read instead of
    /// giving up, and reports the drift so the result is never used to remove
    /// songs. Statistics need one still snapshot and never pass it.
    private func fetchStableSearch3Catalog(
        path: String,
        toleratesDriftOnLastAttempt: Bool = false,
        retainingSongs: Bool = true,
        usesScanPrefetch: Bool? = nil,
        resetAttempt: () -> Void = {},
        onValidatedPage: ([SubsonicChild]) throws -> Void = { _ in }
    ) async throws -> [SubsonicChild]? {
        let shouldPrefetch = usesScanPrefetch ?? !retainingSongs
        for attempt in 0..<Self.catalogSnapshotMaximumAttempts {
            do {
                resetAttempt()
                let firstPage = try await (shouldPrefetch
                    ? catalogSongPage(offset: 0, path: path)
                    : search3SongPage(offset: 0, path: path))
                guard !firstPage.isEmpty else { return nil }
                return try await collectSearch3Catalog(
                    firstPage: firstPage,
                    path: path,
                    toleratesDrift: toleratesDriftOnLastAttempt
                        && attempt + 1 == Self.catalogSnapshotMaximumAttempts,
                    retainingSongs: retainingSongs,
                    usesScanPrefetch: shouldPrefetch,
                    onValidatedPage: onValidatedPage
                )
            } catch SubsonicCompatibilityError.catalogChangedDuringPagination {
                guard attempt + 1 < Self.catalogSnapshotMaximumAttempts else {
                    throw SourceError.connectionFailed(
                        "Subsonic search3 catalog changed repeatedly during pagination"
                    )
                }
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(250))
            }
        }
        throw SourceError.connectionFailed("Subsonic search3 catalog snapshot failed")
    }

    private func collectSearch3Catalog(
        firstPage: [SubsonicChild],
        path: String,
        toleratesDrift: Bool,
        retainingSongs: Bool,
        usesScanPrefetch: Bool,
        onValidatedPage: ([SubsonicChild]) throws -> Void
    ) async throws -> [SubsonicChild] {
        var offset = 0
        var page = firstPage
        var seenResultIDs = Set<String>()
        var catalog: [SubsonicChild] = []
        var pagesWithoutNewItems = 0

        while true {
            try Task.checkCancellation()
            var visiblePage: [SubsonicChild] = []
            visiblePage.reserveCapacity(page.count)
            let previousItemCount = seenResultIDs.count
            for child in page {
                try Task.checkCancellation()
                guard seenResultIDs.insert(child.id).inserted else {
                    guard toleratesDrift else {
                        throw SubsonicCompatibilityError.catalogChangedDuringPagination
                    }
                    catalogDriftInLastWalk = true
                    continue
                }
                guard child.isVideo != true else { continue }
                if retainingSongs { catalog.append(child) }
                visiblePage.append(child)
            }

            guard SubsonicCatalogPagingPolicy.isWithinSongLimit(seenResultIDs.count) else {
                throw SourceError.connectionFailed("Subsonic song catalog exceeded the safety limit")
            }
            pagesWithoutNewItems = !page.isEmpty && seenResultIDs.count == previousItemCount
                ? pagesWithoutNewItems + 1 : 0
            guard pagesWithoutNewItems < 3 else {
                throw SubsonicCompatibilityError.catalogChangedDuringPagination
            }
            try onValidatedPage(visiblePage)
            guard let nextOffset = SubsonicCatalogPagingPolicy.nextOffset(
                currentOffset: offset,
                receivedCount: page.count,
                pageSize: SubsonicCatalogPagingPolicy.songPageSize(serverType: serverType),
                continuesAfterShortPage: true
            ) else { return catalog }
            offset = nextOffset
            page = try await (usesScanPrefetch
                ? catalogSongPage(offset: offset, path: path)
                : search3SongPage(offset: offset, path: path))
        }
    }

    private func yieldSearch3Catalog(
        _ catalog: [SubsonicChild],
        continuation: AsyncThrowingStream<ConnectorScannedSong, Error>.Continuation
    ) throws {
        for child in catalog {
            try Task.checkCancellation()
            let song = buildSong(from: child, recordsCatalogObservation: true)
            continuation.yield(
                ConnectorScannedSong(
                    song: song,
                    displayName: child.title ?? song.title,
                    titleMetadataInspected: ServerCatalogMetadataInspectionPolicy.hasUsableTitle(
                        child.title
                    ),
                    folderLocation: libraryFolderLocation(for: child)
                )
            )
        }
    }

    // MARK: - Server libraries (Navidrome 多库)

    /// 只有 Navidrome 按库组织(见 `MusicSourceType.organizesCatalogByServerLibrary`)。
    private var organizesByLibrary: Bool { sourceType == .navidrome }

    func fetchServerLibraries() async throws -> [ServerLibraryDescriptor] {
        try await connect()
        guard organizesByLibrary else { return [] }
        return try await musicFolderLibraries()
    }

    func takeObservedServerLibraries() async -> [ServerLibraryDescriptor]? {
        defer { observedLibraries = nil }
        return observedLibraries
    }

    private func musicFolderLibraries() async throws -> [ServerLibraryDescriptor] {
        let container: MusicFoldersContainer = try await requestJSON("getMusicFolders")
        return (container.musicFolders?.musicFolder ?? []).map { folder in
            let name = folder.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return ServerLibraryDescriptor(
                id: String(folder.id),
                name: name.isEmpty ? "Music" : name,
                kind: SubsonicLibraryScopePolicy.kind(forLibraryName: name)
            )
        }
    }

    /// Resolve exclusions before songs; multi-library membership arrives with album metadata.
    private func prepareLibraryScope(refreshing: Bool) async throws {
        guard organizesByLibrary, refreshing || libraryScope == nil else { return }
        let libraries = try await musicFolderLibraries()
        let allIDs = libraries.map(\.id)
        let included = SubsonicLibraryScopePolicy.includedLibraryIDs(all: allIDs, excluded: excludedLibraryIDs)
        let scope = LibraryScope(
            includedLibraryIDs: included,
            soleLibraryID: allIDs.count == 1 ? allIDs[0] : nil,
            libraryIDsByAlbumID: [:]
        )
        libraryScope = scope
        observedLibraries = libraries
    }

    func beginCatalogEnrichment(scanID: UUID, revision: String?) async throws {
        if catalogScanID == scanID, catalogRevision == revision { return }
        albumMetadataTask?.cancel()
        prefetchedSongPage?.task.cancel()
        albumMetadataTask = nil
        prefetchedSongPage = nil
        albumMetadataProgress = nil
        catalogScanID = scanID
        catalogRevision = revision
        catalogPreparationID = UUID()
        catalogAlbums = [:]
        provisionalAlbumArtists = [:]
        clearCatalogObservations()
        overlappingAlbumLibraries = false
        legacyAlbumSearchScopes = []
        usesLegacyAlbumWalk = false
        do {
            try await connect()
            try await prepareLibraryScope(refreshing: true)
        } catch {
            if catalogScanID == scanID {
                catalogScanID = nil
                clearCatalogObservations()
            }
            throw error
        }
    }

    private func ensureCatalogPreparation() async throws {
        if catalogScanID == nil {
            try await beginCatalogEnrichment(scanID: UUID(), revision: nil)
        }
    }

    private var albumScopes: [String] {
        if libraryScope?.includedLibraryIDs?.isEmpty == true { return [] }
        guard organizesByLibrary, let libraries = observedLibraries, libraries.count > 1 else { return [""] }
        return libraryScope?.includedLibraryIDs ?? libraries.map(\.id)
    }

    private func startAlbumMetadataIfNeeded() {
        guard albumMetadataTask == nil else { return }
        let preparationID = catalogPreparationID
        albumMetadataTask = Task {
            do {
                try await self.loadAlbumMetadata(preparationID: preparationID)
            } catch {
                if OperationCancellationPolicy.isCancellation(error) { throw CancellationError() }
                plog("Subsonic album metadata unavailable; keeping song metadata source=\(sourceID.prefix(8)): \(error.localizedDescription)")
            }
        }
    }

    func finishCatalogEnrichment(scanID: UUID, progress: (@Sendable (Int) async -> Void)?) async throws -> ServerCatalogEnrichment? {
        guard catalogScanID == scanID else { return nil }
        if usesLegacyAlbumWalk, albumMetadataTask == nil, albumScopes == [""] || albumScopes.isEmpty { return nil }
        startAlbumMetadataIfNeeded()
        albumMetadataProgress = progress
        let preparationID = catalogPreparationID
        let task = albumMetadataTask
        defer { if catalogPreparationID == preparationID { albumMetadataProgress = nil } }
        try await withTaskCancellationHandler {
            try await task?.value
            try Task.checkCancellation()
        } onCancel: { task?.cancel() }
        guard catalogScanID == scanID, catalogPreparationID == preparationID else { throw CancellationError() }
        return ServerCatalogEnrichment(albums: catalogAlbums, hasOverlappingLibraries: overlappingAlbumLibraries)
    }

    func endCatalogEnrichment(scanID: UUID) async {
        guard catalogScanID == scanID else { return }
        albumMetadataTask?.cancel()
        prefetchedSongPage?.task.cancel()
        albumMetadataTask = nil
        prefetchedSongPage = nil
        albumMetadataProgress = nil
        catalogScanID = nil
        catalogPreparationID = UUID()
        provisionalAlbumArtists = [:]
        catalogAlbums = [:]
        legacyAlbumSearchScopes = []
    }

    private func catalogSongPage(offset: Int, path: String, pageSize: Int? = nil) async throws -> [SubsonicChild] {
        let width = pageSize ?? SubsonicCatalogPagingPolicy.songPageSize(serverType: serverType)
        guard catalogScanID != nil else { return try await search3SongPage(offset: offset, path: path, pageSize: width) }
        let pageTask: Task<[SubsonicChild], Error>
        if let pending = prefetchedSongPage, pending.path == path, pending.offset == offset, pending.size == width {
            pageTask = pending.task
        } else {
            prefetchedSongPage?.task.cancel()
            pageTask = Task { try await self.search3SongPage(offset: offset, path: path, pageSize: width) }
        }
        prefetchedSongPage = nil
        let preparationID = catalogPreparationID
        let metadataTask = albumMetadataTask
        let page = try await withTaskCancellationHandler {
            let page = try await pageTask.value
            try Task.checkCancellation()
            return page
        } onCancel: {
            pageTask.cancel()
            metadataTask?.cancel()
        }
        guard preparationID == catalogPreparationID else { throw CancellationError() }
        if !page.isEmpty {
            // Derive the next offset from the received width, including capped pages.
            let nextOffset = offset + page.count
            let next = Task { try await self.search3SongPage(offset: nextOffset, path: path, pageSize: width) }
            prefetchedSongPage = (path, nextOffset, width, next)
            startAlbumMetadataIfNeeded()
        }
        return page
    }

    private func loadAlbumMetadata(preparationID: UUID) async throws {
        let scopes = albumScopes
        let wideAlbums = serverType?.lowercased() == "navidrome"
        let cacheKey = Self.hash(([baseURL.absoluteString, username, wideAlbums ? "search3-albums-v3" : "albums-v3"] + scopes.sorted()).joined(separator: "\0"))
        let revision = catalogRevision
        let store = albumCatalogStore
        var checkpoint = await Task.detached(priority: .utility) {
            try? store?.claim(key: cacheKey, revision: revision, scopes: scopes)
        }.value ?? SubsonicAlbumCatalogStore.Checkpoint(
            token: UUID().uuidString, offsets: Dictionary(uniqueKeysWithValues: scopes.map { ($0, 0) }),
            firstPageIDs: [:], albums: [:], hasOverlappingLibraries: false
        )
        try Task.checkCancellation()
        guard preparationID == catalogPreparationID else { throw CancellationError() }
        var publishesMetadata = true
        defer {
            if publishesMetadata, !Task.isCancelled, preparationID == catalogPreparationID {
                catalogAlbums = checkpoint.albums
                overlappingAlbumLibraries = checkpoint.hasOverlappingLibraries
            }
        }
        if checkpoint.isComplete { return }
        var completedEntries = checkpoint.albums.count
        for scope in scopes {
            guard checkpoint.offsets[scope] != -1 else { continue }
            var offset = checkpoint.offsets[scope] ?? 0
            if offset > 0 {
                let first = try await albumMetadataPage(offset: 0, scope: scope, wide: wideAlbums)
                if first.map(\.id) != checkpoint.firstPageIDs[scope] {
                    let staleToken = checkpoint.token
                    try await Task.detached(priority: .utility) {
                        try store?.invalidate(key: cacheKey, token: staleToken)
                    }.value
                    // Restart this metadata walk; song receipts remain independent.
                    guard preparationID == catalogPreparationID else { throw CancellationError() }
                    catalogAlbums = [:]
                    publishesMetadata = false
                    return try await loadAlbumMetadata(preparationID: preparationID)
                }
            }
            var pagesWithoutNewAlbums = 0
            var seenScopeIDs = Set<String>()
            while offset >= 0 {
                try Task.checkCancellation()
                let albums = try await albumMetadataPage(offset: offset, scope: scope, wide: wideAlbums)
                guard preparationID == catalogPreparationID else { throw CancellationError() }
                if offset == 0 { checkpoint.firstPageIDs[scope] = albums.map(\.id) }
                var newAlbums = 0
                for album in albums {
                    if seenScopeIDs.insert(album.id).inserted { newAlbums += 1 }
                    if let previous = checkpoint.albums[album.id] {
                        if let previousLibrary = previous.libraryID, let library = album.libraryID, previousLibrary != library {
                            checkpoint.hasOverlappingLibraries = true
                        }
                    }
                    checkpoint.albums[album.id] = album
                }
                pagesWithoutNewAlbums = !albums.isEmpty && newAlbums == 0 ? pagesWithoutNewAlbums + 1 : 0
                guard pagesWithoutNewAlbums < 3,
                      SubsonicCatalogPagingPolicy.isWithinAlbumLimit(checkpoint.albums.count) else {
                    throw SourceError.connectionFailed("Subsonic album catalog exceeded the paging safety limit")
                }
                // An empty page is authoritative even when a server caps page widths.
                let nextOffset = albums.isEmpty ? -1 : offset + albums.count
                checkpoint.offsets[scope] = nextOffset
                let saved = SubsonicAlbumCatalogStore.Checkpoint(
                    token: checkpoint.token, offsets: checkpoint.offsets, firstPageIDs: checkpoint.firstPageIDs,
                    albums: [:], hasOverlappingLibraries: checkpoint.hasOverlappingLibraries)
                let savedOffset = offset
                await Task.detached(priority: .utility) {
                    try? store?.savePage(key: cacheKey, checkpoint: saved, scope: scope, offset: savedOffset, albums: albums)
                }.value
                try Task.checkCancellation()
                guard preparationID == catalogPreparationID else { throw CancellationError() }
                completedEntries += albums.count
                await albumMetadataProgress?(completedEntries)
                offset = nextOffset
            }
        }
    }

    private func albumMetadataPage(offset: Int, scope: String, wide: Bool) async throws -> [ServerCatalogAlbumMetadata] {
        let albums: [AlbumSummary]
        let folder = scope.isEmpty ? [] : [URLQueryItem(name: "musicFolderId", value: scope)]
        if wide && !legacyAlbumSearchScopes.contains(scope) {
            let container: Search3Container = try await requestJSON("search3", query: [
                URLQueryItem(name: "query", value: ""), URLQueryItem(name: "artistCount", value: "0"),
                URLQueryItem(name: "songCount", value: "0"), URLQueryItem(name: "albumCount", value: "2000"),
                URLQueryItem(name: "albumOffset", value: String(offset))
            ] + folder)
            guard let result = container.searchResult3 else { throw SubsonicCompatibilityError.directCatalogUnavailable }
            if let page = result.album {
                albums = page
            } else if offset == 0 {
                legacyAlbumSearchScopes.insert(scope)
                // Older servers can expose song search but omit album search.
                return try await albumMetadataPage(offset: offset, scope: scope, wide: false)
            } else {
                albums = []
            }
        } else {
            let container: AlbumListContainer = try await requestJSON("getAlbumList2", query: [
                URLQueryItem(name: "type", value: "alphabeticalByName"), URLQueryItem(name: "size", value: String(Self.pageSize)),
                URLQueryItem(name: "offset", value: String(offset))
            ] + folder)
            guard let result = container.albumList2 else { throw SubsonicCompatibilityError.directCatalogUnavailable }
            albums = result.album ?? []
        }
        return albums.map { album in
            let artistNames = Self.distinctArtistNames(from: album.artists)
            return ServerCatalogAlbumMetadata(
                id: album.id,
                artist: Self.cleaned(album.artist, unknown: "[Unknown Artist]"),
                artists: artistNames.count > 1 ? artistNames : nil,
                created: album.created.flatMap(Self.parseCatalogDate),
                libraryID: scope.isEmpty ? libraryScope?.soleLibraryID : scope,
                releaseType: album.releaseTypes?.value, version: album.version?.value
            )
        }
    }

    private func musicFolderID(from path: String) -> String? {
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard components.count == 2,
              String(components[0]).caseInsensitiveCompare("folders") == .orderedSame else { return nil }
        return String(components[1])
    }

    // MARK: - Playback URLs

    /// 按网络选择传输音质时用的取流地址。`plan` 为 `.original` 时逐字转发给
    /// 既有实现 —— 默认设置下这条重载与原方法完全等价。
    func streamingURL(for path: String, transcode plan: SourceTranscodePlan) async throws -> URL? {
        guard let bitRate = plan.transcodedBitRateKbps else {
            return try await streamingURL(for: path)
        }
        try await connect()
        guard let songID = songID(from: path) else { throw SourceError.fileNotFound(path) }
        // 服务端转码流: 长度未知、不支持 Range。两个标记各司其职 ——
        // transcoded 让播放层别按原文件大小取流, adaptive 让它知道这是本次
        // 网络策略的产物(不写原文件的持久缓存、下完才可拖动)。
        return buildRESTURL(
            method: "stream",
            query: [
                URLQueryItem(name: "id", value: songID),
                URLQueryItem(name: "format", value: (plan.transcodedFormat ?? .mp3).rawValue),
                URLQueryItem(name: "maxBitRate", value: String(bitRate)),
                URLQueryItem(name: SourceStreamQuery.transcoded, value: "1"),
                URLQueryItem(name: SourceStreamQuery.adaptive, value: "1")
            ]
        )
    }

    func streamingURL(for path: String) async throws -> URL? {
        try await connect()
        guard let songID = songID(from: path) else { throw SourceError.fileNotFound(path) }
        let format = AudioFormat.from(fileExtension: (path as NSString).pathExtension)

        if let format, Self.requiresServerTranscode(format) {
            // 本地解不了 → 服务端转码 mp3 渐进流。带 transcoded 标记让播放层
            // 走 AVAssetReader 渐进解码(不按已知大小做 Range, 不持久缓存)。
            return buildRESTURL(
                method: "stream",
                query: [
                    URLQueryItem(name: "id", value: songID),
                    URLQueryItem(name: "format", value: "mp3"),
                    URLQueryItem(name: "maxBitRate", value: String(Self.transcodeBitRate)),
                    URLQueryItem(name: SourceStreamQuery.transcoded, value: "1")
                ]
            )
        }

        // 原文件流: 字节大小与扫描记录一致, 支持 HTTP Range 稀疏缓存。
        return buildRESTURL(
            method: "stream",
            query: [
                URLQueryItem(name: "id", value: songID),
                URLQueryItem(name: "format", value: "raw")
            ]
        )
    }

    func localURL(for path: String) async throws -> URL {
        try await connect()
        guard let songID = songID(from: path) else { throw SourceError.fileNotFound(path) }

        let generation = mediaTransportGeneration
        let ext = (path as NSString).pathExtension.lowercased()
        let isDescriptor = ext == "strm"
        var fileURL = resolvedMediaCacheURLs[songID]
            ?? cacheDirectory.appendingPathComponent("\(songID).\(ext.isEmpty ? "bin" : ext)")
        // A legacy .strm cache may contain the descriptor instead of audio.
        if isDescriptor, resolvedMediaCacheURLs[songID] == nil {
            fileURL = cacheDirectory.appendingPathComponent("\(songID).bin")
        }
        if FileManager.default.fileExists(atPath: fileURL.path) { return fileURL }

        // A server-owned STRM must use stream: download may return the small
        // descriptor itself. Its catalogue size is not the media byte count.
        let downloaded: (URL, HTTPURLResponse, Data)
        if isDescriptor {
            guard let remoteURL = buildRESTURL(method: "stream", query: [
                URLQueryItem(name: "id", value: songID),
                URLQueryItem(name: "format", value: "raw")
            ]) else {
                throw SourceError.fileNotFound(path)
            }
            downloaded = try await downloadAudio(from: remoteURL, generation: generation)
        } else {
            downloaded = try await downloadOriginalFile(songID: songID, path: path, generation: generation)
        }
        let (temporaryURL, http, prefix) = downloaded
        do {
            try checkMediaTransportGeneration(generation)
            if isDescriptor {
                let mediaExtension = AudioFileSignaturePolicy.inspect(prefix).parserFileExtension
                    ?? http.url.flatMap { AudioFormat.from(fileExtension: $0.pathExtension)?.rawValue }
                    ?? "bin"
                fileURL = cacheDirectory.appendingPathComponent("\(songID).\(mediaExtension)")
            }
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try? FileManager.default.removeItem(at: temporaryURL)
            } else {
                // 缓存目录只在建连接器时建过一次,清理这个源的缓存会把它整个删掉。
                try FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try FileManager.default.moveItem(at: temporaryURL, to: fileURL)
            }
            if isDescriptor { resolvedMediaCacheURLs[songID] = fileURL }
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
        return fileURL
    }

    /// Local audio processing uses the permitted playback stream even when
    /// Navidrome disables downloads. The caller owns this uncached file.
    func temporaryAudioProcessingURL(for path: String) async throws -> URL {
        try await connect()
        guard let songID = songID(from: path),
              let remoteURL = buildRESTURL(method: "stream", query: [
                URLQueryItem(name: "id", value: songID),
                URLQueryItem(name: "format", value: "raw")
              ]) else { throw SourceError.fileNotFound(path) }
        let generation = mediaTransportGeneration
        let (temporaryURL, http, prefix) = try await downloadAudio(from: remoteURL, generation: generation)
        do {
            try checkMediaTransportGeneration(generation)
            let ext = AudioFileSignaturePolicy.inspect(prefix).parserFileExtension
                ?? AudioFormat.from(fileExtension: (path as NSString).pathExtension)?.rawValue
                ?? http.url.flatMap { AudioFormat.from(fileExtension: $0.pathExtension)?.rawValue }
                ?? "bin"
            let fileURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("primuse-audio-processing-\(UUID().uuidString).\(ext)")
            try FileManager.default.moveItem(at: temporaryURL, to: fileURL)
            return fileURL
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    /// 整首原文件。先走 `download`; 服务器拒绝下载(管理员关了下载: Navidrome 回 Subsonic
    /// 错误 50, 代理或别的实现回 HTTP 403)时改走 `stream?format=raw` —— 不转码, 字节与原文件
    /// 一致, 播放本来就用它。之后这个连接器直接走 stream。读标签的整首兜底和别处要整首
    /// 原文件(`localURL`)的都经过这里, 以前在关了下载的服务器上一律失败。
    private func downloadOriginalFile(
        songID: String,
        path: String,
        generation: UInt64
    ) async throws -> (URL, HTTPURLResponse, Data) {
        if !downloadEndpointRejected {
            guard let downloadURL = buildRESTURL(
                method: "download",
                query: [URLQueryItem(name: "id", value: songID)]
            ) else {
                throw SourceError.fileNotFound(path)
            }
            do {
                return try await downloadAudio(
                    from: downloadURL,
                    generation: generation,
                    recognizesDownloadRejection: true
                )
            } catch let rejection as SubsonicDownloadRejection {
                downloadEndpointRejected = true
                plog("⚠️ Subsonic '\(sourceID.prefix(8))' rejected download (\(rejection.reason)); using the raw stream for complete files")
                do {
                    return try await downloadRawOriginalStream(songID: songID, path: path, generation: generation)
                } catch is SubsonicTranscodedRawStream {
                    throw rejection.underlying
                }
            }
        }
        do {
            return try await downloadRawOriginalStream(songID: songID, path: path, generation: generation)
        } catch let transcoded as SubsonicTranscodedRawStream {
            throw SourceError.connectionFailed(transcoded.reason)
        }
    }

    /// `stream?format=raw` 的整首。服务端没照 raw 原样给(文件头认出来是另一种编码)时
    /// 宁可失败: 转码过的字节拿去读标签或者当原文件缓存都不对。
    private func downloadRawOriginalStream(
        songID: String,
        path: String,
        generation: UInt64
    ) async throws -> (URL, HTTPURLResponse, Data) {
        guard let streamURL = buildRESTURL(method: "stream", query: [
            URLQueryItem(name: "id", value: songID),
            URLQueryItem(name: "format", value: "raw")
        ]) else {
            throw SourceError.fileNotFound(path)
        }
        let downloaded = try await downloadAudio(from: streamURL, generation: generation)
        let signature = AudioFileSignaturePolicy.inspect(downloaded.2)
        if SubsonicOriginalFileRoutePolicy.rawStreamLooksTranscoded(
            declaredExtension: (path as NSString).pathExtension,
            signature: signature
        ) {
            try? FileManager.default.removeItem(at: downloaded.0)
            throw SubsonicTranscodedRawStream(
                reason: "Subsonic raw stream arrived as \(signature.rawValue), not the original file"
            )
        }
        return downloaded
    }

    private func downloadAudio(
        from remoteURL: URL,
        generation: UInt64,
        recognizesDownloadRejection: Bool = false
    ) async throws -> (URL, HTTPURLResponse, Data) {
        var request = URLRequest(url: remoteURL)
        request.timeoutInterval = 120
        let (temporaryURL, response) = try await mediaResponseFollowingRedirects(
            for: request,
            load: { request, session in
                try await TrustedHTTPTransport.downloadWithoutRedirects(for: request, session: session)
            },
            discard: { try? FileManager.default.removeItem(at: $0) }
        )
        do {
            try checkMediaTransportGeneration(generation)
            guard let http = response as? HTTPURLResponse else {
                throw SourceError.connectionFailed("Invalid Subsonic download response")
            }
            guard http.statusCode == 200 else {
                if recognizesDownloadRejection,
                   SubsonicOriginalFileRoutePolicy.downloadIsRejected(
                    httpStatus: http.statusCode,
                    subsonicErrorCode: nil
                   ) {
                    throw SubsonicDownloadRejection(
                        reason: "HTTP \(http.statusCode)",
                        underlying: mediaHTTPError(http)
                    )
                }
                throw mediaHTTPError(http)
            }
            let handle = try FileHandle(forReadingFrom: temporaryURL)
            let prefix: Data
            do {
                defer { try? handle.close() }
                prefix = try handle.read(upToCount: 64 * 1024) ?? Data()
            }
            if let failure = Self.mediaResponseFailure(in: prefix) {
                let error = Self.error(from: failure.error)
                if recognizesDownloadRejection,
                   SubsonicOriginalFileRoutePolicy.downloadIsRejected(
                    httpStatus: nil,
                    subsonicErrorCode: failure.error?.code
                   ) {
                    throw SubsonicDownloadRejection(
                        reason: failure.error?.message ?? "Subsonic error \(failure.error?.code ?? 0)",
                        underlying: error
                    )
                }
                throw error
            }
            guard !prefix.isEmpty, !httpMediaResponseLooksLikeErrorBody(http, data: prefix) else {
                throw SourceError.connectionFailed("Subsonic returned a non-audio response")
            }
            return (temporaryURL, http, prefix)
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        let localURL = try await localURL(for: path)
        return AsyncThrowingStream { continuation in
            Task {
                do {
                    let handle = try FileHandle(forReadingFrom: localURL)
                    defer { try? handle.close() }
                    while true {
                        let chunk = try handle.read(upToCount: 64 * 1024) ?? Data()
                        if chunk.isEmpty { break }
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    /// HTTP Range 读取原文件流 —— 给 prewarm(head+tail) 与 CloudPlaybackSource
    /// 稀疏缓存用。负 offset(从尾部)用 HTTP suffix range 兜底, 但服务端源
    /// 元数据齐全, backfill 跳过它, 正常只会收到正 offset。
    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        try await connect()
        guard let rangeHeader = SafeByteRange.httpHeader(offset: offset, length: length) else {
            return Data()
        }
        guard let songID = songID(from: path),
              let url = buildRESTURL(
                  method: "stream",
                  query: [
                    URLQueryItem(name: "id", value: songID),
                    URLQueryItem(name: "format", value: "raw")
                  ]
              ) else {
            throw SourceError.fileNotFound(path)
        }

        var request = URLRequest(url: url)
        request.setValue(rangeHeader, forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let requestedBytes = Int(clamping: max(length, 0))
        let responseLimit = requestedBytes > Int.max - 64 * 1024
            ? Int.max
            : requestedBytes + 64 * 1024
        let (data, response) = try await mediaResponseFollowingRedirects(
            for: request,
            load: { request, session in
                try await TrustedHTTPTransport.dataWithoutRedirects(
                    for: request,
                    session: session,
                    maxBytes: max(PlainHTTPClient.defaultMaxBytes, responseLimit)
                )
            },
            discard: { _ in }
        )
        guard let http = response as? HTTPURLResponse else {
            throw SourceError.connectionFailed("Invalid Subsonic range response")
        }
        guard (200...299).contains(http.statusCode) else { throw mediaHTTPError(http) }
        if http.statusCode == 200, let error = Self.mediaResponseError(in: data) { throw error }
        guard !httpMediaResponseLooksLikeErrorBody(http, data: data) else {
            throw SourceError.connectionFailed("Subsonic returned a non-audio response")
        }
        switch http.statusCode {
        case 206:
            guard HTTPByteRangeResponsePolicy.validatedTotalLength(
                contentRange: http.value(forHTTPHeaderField: "Content-Range"),
                contentLength: http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init),
                bodyLength: data.count,
                requestedOffset: offset,
                requestedLength: length
            ) != nil else {
                throw SourceError.connectionFailed("Invalid Subsonic Content-Range response")
            }
            return data
        case 200:
            guard HTTPByteRangeResponsePolicy.acceptsWholeResourceResponse(
                bodyLength: data.count,
                requestedOffset: offset,
                requestedLength: length
            ) else {
                throw SourceError.connectionFailed("Subsonic server ignored the byte Range request")
            }
            return data
        default:
            throw RemoteMediaHTTPError(
                service: "Subsonic",
                statusCode: http.statusCode,
                retryAfter: RemoteMediaHTTPError.retryDelay(from: http)
            )
        }
    }

    private func checkMediaTransportGeneration(_ generation: UInt64) throws {
        try Task.checkCancellation()
        guard generation == mediaTransportGeneration else { throw CancellationError() }
    }

    private func mediaHTTPError(_ response: HTTPURLResponse) -> RemoteMediaHTTPError {
        RemoteMediaHTTPError(
            service: "Subsonic", statusCode: response.statusCode,
            retryAfter: RemoteMediaHTTPError.retryDelay(from: response)
        )
    }

    private func mediaResponseFollowingRedirects<Payload: Sendable>(
        for request: URLRequest,
        load: @Sendable (URLRequest, URLSession) async throws -> (Payload, URLResponse),
        discard: @Sendable (Payload) -> Void
    ) async throws -> (Payload, URLResponse) {
        let generation = mediaTransportGeneration
        return try await TrustedHTTPTransport.mediaResponseFollowingRedirects(
            for: request,
            session: mediaSession,
            validate: { try await self.checkMediaTransportGeneration(generation) },
            load: load,
            discard: discard
        )
    }

    // MARK: - Scrobble (ServerScrobblingConnector)

    /// 「已播放」带上听满的时间(毫秒):补报时服务器按它记,不记成补报那一刻。
    func scrobble(songPath: String, submission: Bool, playedAt: Date) async throws {
        guard let songID = songID(from: songPath), !songID.isEmpty else {
            throw ServerPlaybackReportError.invalidSongReference
        }
        try await connect()
        let container: EmptyContainer
        do {
            container = try await responseJSON(
                "scrobble",
                query: SubsonicScrobbleRequest.queryItems(
                    songID: songID,
                    submission: submission,
                    playedAt: playedAt
                )
            )
        } catch let statusError as SubsonicHTTPStatusError {
            throw ServerPlaybackReportError.httpStatus(statusError.statusCode)
        }
        guard container.status == "ok" else {
            throw Self.scrobbleError(from: container.error)
        }
    }

    /// 应用层错误:40/41 认证不过,0 是服务器自己出错(一会儿再试),其余(缺参数、无权、
    /// 找不到这首……)再报也一样。
    private static func scrobbleError(from error: SubsonicError?) -> Error {
        guard let error else { return ServerPlaybackReportError.serverFailure("Subsonic scrobble failed") }
        switch error.code {
        case 40, 41:
            return SourceError.authenticationFailed
        case 0:
            return ServerPlaybackReportError.serverFailure(error.message ?? "Subsonic error 0")
        default:
            return ServerPlaybackReportError.rejected(error.message ?? "Subsonic error \(error.code)")
        }
    }

    // MARK: - Lyrics (ServerLyricsConnector)

    func fetchServerLyrics(for path: String) async -> String? {
        await readServerLyrics(for: path).sourceText
    }

    func readServerLyrics(for path: String) async -> ServerLyricsReadResult {
        guard let songID = songID(from: path) else { return .unavailable }
        do {
            try await connect()
            // Airsonic's legacy API has no structured lyrics endpoint.
            if isOpenSubsonic { return try await modernLyrics(songID: songID) }
            guard let content = try await legacyLyrics(songID: songID),
                  !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .absent
            }
            return .content(content)
        } catch {
            return .unavailable
        }
    }

    /// OpenSubsonic getLyricsBySongId —— 结构化(可带时间轴)歌词。
    private func modernLyrics(songID: String) async throws -> ServerLyricsReadResult {
        // songLyrics v2 gates cue-level karaoke timing behind enhanced=true.
        // Most older servers ignore the optional parameter and keep returning
        // the version 1 line array. If one rejects unknown parameters, retry
        // the original request so enabling karaoke does not regress lyrics.
        let container: LyricsContainer
        do {
            container = try await requestJSON(
                "getLyricsBySongId",
                query: [
                    URLQueryItem(name: "id", value: songID),
                    URLQueryItem(name: "enhanced", value: "true"),
                ]
            )
        } catch {
            try Task.checkCancellation()
            do {
                container = try await requestJSON(
                      "getLyricsBySongId",
                      query: [URLQueryItem(name: "id", value: songID)]
                )
            } catch {
                try Task.checkCancellation()
                throw error
            }
        }
        return OpenSubsonicLyricsConverter.read(from: container.lyricsList?.structuredLyrics ?? [])
    }

    /// 老 Subsonic getLyrics —— 按 artist+title 匹配, 只返回无时间轴纯文本。
    /// 给非 OpenSubsonic 服务端(Airsonic 等)兜底。先 getSong 拿 artist/title。
    private func legacyLyrics(songID: String) async throws -> String? {
        let songContainer: GetSongContainer = try await requestJSON(
            "getSong",
            query: [URLQueryItem(name: "id", value: songID)]
        )
        guard let child = songContainer.song, let title = child.title else { return nil }
        var query = [URLQueryItem(name: "title", value: title)]
        if let artist = Self.cleaned(child.artist, unknown: "[Unknown Artist]")
            ?? Self.cleaned(child.displayArtist, unknown: "[Unknown Artist]") {
            query.append(URLQueryItem(name: "artist", value: artist))
        }
        let container: LegacyLyricsContainer = try await requestJSON("getLyrics", query: query)
        guard let text = container.lyrics?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        return text
    }

    // MARK: - Server playlists

    /// `getPlaylists` 列出当前用户可播放的歌单(含别人分享的 public 歌单),
    /// 再逐个 `getPlaylist` 取曲目。两个方法自 Subsonic API 1.0.0 就存在,
    /// Navidrome / Airsonic / gonic / Ampache 全家族都实现, 因此不做能力探测。
    ///
    /// 单个歌单取曲目失败只跳过它, 不让整次同步失败 —— 一个坏歌单不该挡住
    /// 其余歌单。`getPlaylist` 规范上没有分页参数, 一次返回全部 `entry`。
    func fetchServerPlaylists() async throws -> ServerPlaylistSnapshot {
        try await fetchServerPlaylists(progress: { _ in })
    }

    func fetchServerPlaylists(
        progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot {
        try await connect()
        let container: PlaylistsContainer = try await requestJSON("getPlaylists")
        // 一条读不出 id 的歌单不作废整份列表, 只是这一轮不能据此删任何镜像。
        let listed = container.playlists?.playlist?.elements ?? []
        let summaries = listed.compactMap { summary -> (id: String, summary: PlaylistSummary)? in
            guard let summary, let id = summary.id else { return nil }
            return (id, summary)
        }
        let unreadableSummaryCount = listed.count - summaries.count
        if unreadableSummaryCount > 0 {
            plog("⚠️ Subsonic getPlaylists has \(unreadableSummaryCount) unreadable entr(ies); keeping mirrors not seen this round")
        }

        var result: [ServerPlaylist] = []
        var failedPlaylistIDs = Set<String>()
        result.reserveCapacity(summaries.count + 1)
        // 别人的公开歌单也会列出来; 只有管理员能往里加歌。只在真的碰到别人的歌单时
        // 才问一次自己是不是管理员。
        var isAdmin: Bool?
        for (id, summary) in summaries {
            try Task.checkCancellation()
            let playlist: ServerPlaylist
            do {
                playlist = try await serverPlaylistDetail(id: id, summary: summary)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                plog("⚠️ Subsonic getPlaylist '\(summary.name ?? id)' failed: \(error.localizedDescription)")
                failedPlaylistIDs.insert(id)
                continue
            }
            var mirrored = playlist
            if playlist.isReadOnly, !playlist.isSmartPlaylist {
                if isAdmin == nil { isAdmin = await currentUserIsAdmin() }
                if isAdmin == true { mirrored = playlist.withReadOnly(false) }
            }
            result.append(mirrored)
            await progress(mirrored)
        }

        // Airsonic/gonic retain the legacy read-only mirror. Navidrome and the
        // explicit Subsonic source now reconcile getStarred2 into Primuse's
        // system liked playlist, so emitting a second mirror would duplicate it.
        if mirrorsStarredSongsAsPlaylist {
            do {
                let starred: Starred2Container = try await requestJSON("getStarred2")
                let songIDs = starred.starred2?.songIDs ?? []
                // 读不出的也算进自报数量：全都读不出时保留旧镜像，而不是当成收藏被清空。
                let listedCount = songIDs.count + (starred.starred2?.unreadableSongCount ?? 0)
                if listedCount > 0 {
                    let starredPlaylist = ServerPlaylist(
                        id: Self.starredPlaylistID,
                        name: String(localized: "playlist_liked_name"),
                        coverArtReference: starred.starred2?.song.first?.coverArt.flatMap { coverArtURLString(for: $0) },
                        trackIDs: songIDs,
                        tracks: starred.starred2?.tracks ?? [],
                        reportedTrackCount: listedCount
                    )
                    result.append(starredPlaylist)
                    await progress(starredPlaylist)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                failedPlaylistIDs.insert(Self.starredPlaylistID)
                plog("⚠️ Subsonic getStarred2 failed: \(error.localizedDescription)")
            }
        }
        return ServerPlaylistSnapshot(
            playlists: result,
            failedPlaylistIDs: failedPlaylistIDs,
            isIndexComplete: unreadableSummaryCount == 0
        )
    }

    private static let starredPlaylistID = ServerPlaylistWritebackPolicy.starredPseudoPlaylistID

    /// `updatePlaylist` 的 `songIdToAdd` 会原样追加, 重复的也照加, 所以先读一次
    /// 明细只追加还不在里面的; 追加完再读一次, 每首都在才算成功。
    func appendToServerPlaylist(id: String, itemIDs: [String]) async throws -> ServerPlaylist {
        try await connect()
        guard !id.isEmpty, id != Self.starredPlaylistID else {
            throw ServerPlaylistAppendError.readOnly
        }
        let current = try await serverPlaylistDetail(id: id, summary: nil)
        if current.isSmartPlaylist {
            throw ServerPlaylistAppendError.readOnly
        }
        if current.isReadOnly, await !currentUserIsAdmin() {
            throw ServerPlaylistAppendError.readOnly
        }
        let present = Set(current.trackIDs)
        var seen = present
        let missing = itemIDs.filter { seen.insert($0).inserted }
        guard !missing.isEmpty else { return current }

        // 全走 GET 查询串, 一次一百首, 免得 URL 超出服务器 / 反代的长度上限。
        var offset = 0
        while offset < missing.count {
            try Task.checkCancellation()
            let chunk = missing[offset..<min(offset + 100, missing.count)]
            var query = [URLQueryItem(name: "playlistId", value: id)]
            query.append(contentsOf: chunk.map { URLQueryItem(name: "songIdToAdd", value: $0) })
            let _: EmptyContainer = try await requestJSON("updatePlaylist", query: query)
            offset += chunk.count
        }

        let refreshed = try await serverPlaylistDetail(id: id, summary: nil)
        let refreshedIDs = Set(refreshed.trackIDs)
        guard missing.allSatisfy(refreshedIDs.contains) else {
            throw ServerPlaylistAppendError.notConfirmed
        }
        return refreshed
    }

    private var pendingRemovals = Set<String>()

    func removeFromServerPlaylist(id: String, itemIDs: Set<String>) async throws -> ServerPlaylistRemovalResult {
        guard !id.isEmpty, id != Self.starredPlaylistID, !itemIDs.isEmpty,
              !itemIDs.contains("") else { throw SourceError.fileNotFound(id) }
        guard pendingRemovals.insert(id).inserted else { throw URLError(.resourceUnavailable) }
        defer { pendingRemovals.remove(id) }
        try await connect()
        var current = try await serverPlaylistDetail(id: id, summary: nil, requiresExactOrder: true)
        while true {
            try Task.checkCancellation()
            // Mirrors show one row per track. Remove every occurrence of that track,
            // using positions from this server response, including duplicates.
            let trackIDs = current.trackIDs
            let batch = Array(trackIDs.indices.reversed().lazy.filter { itemIDs.contains(trackIDs[$0]) }.prefix(100))
            if batch.isEmpty { return .updated(current) }
            if current.isSmartPlaylist { return .readOnly(current) }
            let query = [URLQueryItem(name: "playlistId", value: id)] + batch.map {
                URLQueryItem(name: "songIndexToRemove", value: String($0))
            }
            let response: EmptyContainer
            do {
                response = try await responseJSON("updatePlaylist", query: query)
            } catch let error as SubsonicHTTPStatusError where error.statusCode == 403 {
                return .readOnly(current.withReadOnly(true))
            }
            guard response.status == "ok" else {
                if response.error?.code == 50 { return .readOnly(current.withReadOnly(true)) }
                throw Self.error(from: response.error)
            }
            let removed = Set(batch)
            let expected = current.trackIDs.enumerated().compactMap { removed.contains($0.offset) ? nil : $0.element }
            current = try await serverPlaylistDetail(id: id, summary: nil, requiresExactOrder: true)
            guard current.trackIDs == expected else {
                throw SourceError.connectionFailed(String(localized: "metadata_writeback_media_readback_mismatch"))
            }
        }
    }

    // MARK: - Server playlist reordering (#449)

    private var pendingReorders = Set<String>()
    /// OpenSubsonic `formPost`: 参数可以放进 POST 表单。nil 是这次连接还没问过。
    private var formPostSupport: Bool?
    /// 写操作走 GET 时网址的长度上限。常见反代(nginx、Apache)按 8 KB 截请求行, 留出余量。
    private static let maximumMutationURLLength = 6_000
    /// `updatePlaylist` 一次挪动的条数: 下标和 id 一起放进网址也不会超长。
    private static let playlistMoveBatchSize = 50

    func serverPlaylistForReordering(id: String) async throws -> ServerPlaylist {
        guard !id.isEmpty, id != Self.starredPlaylistID else { throw ServerPlaylistReorderError.readOnly }
        try await connect()
        return try await serverPlaylistDetail(id: id, summary: nil, requiresExactOrder: true)
    }

    /// `updatePlaylist` 只能追加和按下标删, 换先后用 `createPlaylist?playlistId=` 整份重写;
    /// 认不出服务器、或整份放不进网址又不收表单时, 退回 `updatePlaylist` 一批批「删掉再加到末尾」。
    /// 两条路交上去的都只是同一批曲目换了先后, 写完回读, 一项不差才算成功。
    func reorderServerPlaylist(
        id: String,
        expectedTrackIDs: [String],
        orderedTrackIDs: [String]
    ) async throws -> ServerPlaylistReorderResult {
        guard !id.isEmpty, id != Self.starredPlaylistID, !orderedTrackIDs.contains(""),
              ServerPlaylistReorderPolicy.isPermutation(orderedTrackIDs, of: expectedTrackIDs)
        else { throw SourceError.fileNotFound(id) }
        guard pendingReorders.insert(id).inserted else { throw URLError(.resourceUnavailable) }
        defer { pendingReorders.remove(id) }
        try await connect()
        // 紧挨着写之前再读一次: 和排序时读到的有一项不同(别处刚加、删或排过)就不写。
        let current = try await serverPlaylistDetail(id: id, summary: nil, requiresExactOrder: true)
        guard current.trackIDs == expectedTrackIDs else { return .changed(current) }
        if current.isSmartPlaylist { return .readOnly(current) }
        guard orderedTrackIDs != current.trackIDs else { return .updated(current) }
        let accepted: Bool
        do {
            accepted = try await writePlaylistOrder(id: id, from: current.trackIDs, to: orderedTrackIDs)
        } catch let error as SubsonicHTTPStatusError where error.statusCode == 403 {
            accepted = false
        }
        guard accepted else { return .readOnly(current.withReadOnly(true)) }
        let refreshed = try await serverPlaylistDetail(id: id, summary: nil, requiresExactOrder: true)
        guard refreshed.trackIDs == orderedTrackIDs else {
            throw SourceError.connectionFailed(String(localized: "metadata_writeback_media_readback_mismatch"))
        }
        return .updated(refreshed)
    }

    /// `createPlaylist` 带上 `playlistId` 按规范是整份替换, 但不是每家都这么做(有的实现把歌追加
    /// 在后面, 歌单就翻了一倍)。只对确认过替换语义的服务器用它; 自报了别的类型的一律不用。
    private var replacesPlaylistOnCreate: Bool {
        if let serverType = serverType?.lowercased(), !serverType.isEmpty {
            return ["navidrome", "gonic", "airsonic", "airsonic-advanced"].contains(serverType)
        }
        return [.navidrome, .gonic, .airsonic].contains(sourceType)
    }

    /// 返回 false: 服务器明确拒绝(错误码 50), 当前账户改不了这张歌单。
    private func writePlaylistOrder(id: String, from current: [String], to ordered: [String]) async throws -> Bool {
        if replacesPlaylistOnCreate {
            let query = [URLQueryItem(name: "playlistId", value: id)]
                + ordered.map { URLQueryItem(name: "songId", value: $0) }
            if await supportsFormPost() {
                do {
                    let response: EmptyContainer = try await formPostResponseJSON("createPlaylist", form: query)
                    return try Self.playlistWriteAccepted(response)
                } catch let error as SubsonicHTTPStatusError where [404, 405, 413, 415, 501].contains(error.statusCode) {
                    // 服务器声明收表单, 反代却不放行 POST: 这次连接里不再试, 退回下面的写法。
                    formPostSupport = false
                }
            }
            if let url = buildRESTURL(method: "createPlaylist", query: query),
               url.absoluteString.utf8.count <= Self.maximumMutationURLLength {
                let response: EmptyContainer = try await responseJSON("createPlaylist", query: query)
                return try Self.playlistWriteAccepted(response)
            }
        }
        guard let steps = ServerPlaylistReorderPolicy.moveToEndSteps(
            from: current, to: ordered, batchSize: Self.playlistMoveBatchSize
        ) else { throw SourceError.fileNotFound(id) }
        // 每一步在同一个请求里删掉一批、再按新先后加回末尾, 中途停下也一首不丢; 每步都回读核对,
        // 服务器没按预期处理就不再往下挪。
        for step in steps {
            try Task.checkCancellation()
            let query = [URLQueryItem(name: "playlistId", value: id)]
                + step.removedIndices.map { URLQueryItem(name: "songIndexToRemove", value: String($0)) }
                + step.appendedIDs.map { URLQueryItem(name: "songIdToAdd", value: $0) }
            let response: EmptyContainer = try await responseJSON("updatePlaylist", query: query)
            guard try Self.playlistWriteAccepted(response) else { return false }
            let after = try await serverPlaylistDetail(id: id, summary: nil, requiresExactOrder: true)
            guard after.trackIDs == step.expectedTrackIDs else {
                throw SourceError.connectionFailed(String(localized: "metadata_writeback_media_readback_mismatch"))
            }
        }
        return true
    }

    private static func playlistWriteAccepted(_ response: EmptyContainer) throws -> Bool {
        guard response.status == "ok" else {
            if response.error?.code == 50 { return false }
            throw error(from: response.error)
        }
        return true
    }

    /// 只有 OpenSubsonic 服务器能问; 问不到按不支持算, 照旧走 GET。
    private func supportsFormPost() async -> Bool {
        if let formPostSupport { return formPostSupport }
        var supported = false
        if isOpenSubsonic {
            let container: OpenSubsonicExtensionsContainer? = try? await requestJSON("getOpenSubsonicExtensions")
            supported = container?.openSubsonicExtensions?.contains { $0.name == "formPost" } == true
        }
        formPostSupport = supported
        return supported
    }

    /// OpenSubsonic `formPost`: 认证参数照旧放在网址里, 其余参数放进表单, 长歌单也不会撑爆网址。
    private func formPostResponseJSON<C: SubsonicResponseContainer>(_ method: String, form: [URLQueryItem]) async throws -> C {
        guard let url = buildRESTURL(method: method, query: []) else {
            throw SourceError.connectionFailed("Invalid URL for \(method)")
        }
        var components = URLComponents()
        components.queryItems = form
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data((FormSafeQueryURLBuilder.percentEncodedQuery(from: components) ?? "").utf8)
        let (data, response) = try await TrustedHTTPTransport.data(for: request, session: session)
        try validateHTTPStatus(response)
        return try Self.decodedResponse(data)
    }

    func updateServerPlaylistDescription(id: String, description: String) async throws -> ServerPlaylist {
        guard !id.isEmpty, id != Self.starredPlaylistID else {
            throw ServerPlaylistAppendError.readOnly
        }
        try await connect()
        let current = try await serverPlaylistDetail(id: id, summary: nil)
        if current.isSmartPlaylist { throw ServerPlaylistAppendError.readOnly }
        if current.isReadOnly, await !currentUserIsAdmin() { throw ServerPlaylistAppendError.readOnly }
        let text = PlaylistDescriptionPolicy.normalized(description)
        let _: EmptyContainer = try await requestJSON("updatePlaylist", query: [
            URLQueryItem(name: "playlistId", value: id),
            URLQueryItem(name: "comment", value: text)
        ])
        let refreshed = try await serverPlaylistDetail(id: id, summary: nil)
        guard PlaylistDescriptionPolicy.normalized(refreshed.descriptionText ?? "") == text else {
            throw SourceError.connectionFailed(String(localized: "metadata_writeback_media_readback_mismatch"))
        }
        return refreshed
    }

    /// `createPlaylist` 只带名字, 建一个空歌单。OpenSubsonic 与 API 1.14 起响应里带着新歌单;
    /// 更老的实现只回 ok, 这时到歌单列表里找刚才还没有、名字对得上的那一个。
    func createServerPlaylist(named name: String) async throws -> ServerPlaylist {
        try await connect()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SourceError.connectionFailed("Playlist name is empty") }
        let before: PlaylistsContainer = try await requestJSON("getPlaylists")
        let existingIDs = Set((before.playlists?.playlist?.elements ?? []).compactMap { $0?.id })
        let created: PlaylistContainer = try await requestJSON(
            "createPlaylist",
            query: [URLQueryItem(name: "name", value: trimmed)]
        )
        if let id = created.playlist?.id, !id.isEmpty {
            return try await serverPlaylistDetail(id: id, summary: nil)
        }
        let after: PlaylistsContainer = try await requestJSON("getPlaylists")
        let summary = (after.playlists?.playlist?.elements ?? []).compactMap { $0 }.last { summary in
            guard let id = summary.id, !existingIDs.contains(id) else { return false }
            return summary.name?.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
        }
        guard let summary, let id = summary.id else { throw ServerPlaylistAppendError.notConfirmed }
        return try await serverPlaylistDetail(id: id, summary: summary)
    }

    private func serverPlaylistDetail(id: String, summary: PlaylistSummary?, requiresExactOrder: Bool = false) async throws -> ServerPlaylist {
        let detail: PlaylistContainer = try await requestJSON(
            "getPlaylist",
            query: [URLQueryItem(name: "id", value: id)]
        )
        guard let playlist = detail.playlist else {
            throw SourceError.connectionFailed("Subsonic getPlaylist returned no playlist detail")
        }
        let entries = playlist.entry?.elements ?? []
        let trackIDs = entries.compactMap { $0?.id }
        if requiresExactOrder {
            guard playlist.id == nil || playlist.id == id,
                  playlist.entry != nil || playlist.songCount == 0,
                  trackIDs.count == entries.count, !trackIDs.contains(""),
                  playlist.songCount.map({ $0 == trackIDs.count }) ?? true else {
                throw SourceError.connectionFailed(String(localized: "metadata_writeback_media_readback_mismatch"))
            }
        }
        if trackIDs.count < entries.count {
            plog("⚠️ Subsonic getPlaylist '\(playlist.name ?? id)' skipped \(entries.count - trackIDs.count) unreadable entr(ies)")
        }
        // 名字缺失时退回服务端 ID, 保证镜像歌单不会出现空标题。
        let name = Self.cleaned(playlist.name ?? summary?.name, unknown: "") ?? id
        // OpenSubsonic 的 `readonly` 标的是 Navidrome 智能歌单; 属主不是自己的
        // 歌单先按只读算, 管理员身份由调用方再核一次。
        let isSmart = playlist.readonly ?? summary?.readonly ?? false
        let owner = playlist.owner ?? summary?.owner
        let ownedByOther = owner.map { $0.caseInsensitiveCompare(username) != .orderedSame } ?? false
        return ServerPlaylist(
            id: id,
            name: name,
            coverArtReference: (playlist.coverArt ?? summary?.coverArt)
                .flatMap { coverArtURLString(for: $0) },
            trackIDs: trackIDs,
            tracks: entries.compactMap { $0?.playlistTrack },
            reportedTrackCount: playlist.songCount ?? summary?.songCount,
            isReadOnly: isSmart || ownedByOther,
            isSmartPlaylist: isSmart,
            descriptionText: playlist.comment ?? summary?.comment ?? ""
        )
    }

    private func currentUserIsAdmin() async -> Bool {
        let user: TagEditorUserContainer? = try? await requestJSON(
            "getUser",
            query: [URLQueryItem(name: "username", value: username)]
        )
        return user?.user?.adminRole == true
    }

    // MARK: - Server favorites

    func fetchServerFavorites() async throws -> ServerFavoriteSnapshot {
        try await connect()
        return try await fetchServerFavoriteSnapshot()
    }

    func setServerFavorite(
        itemID: String,
        isFavorite: Bool
    ) async throws -> ServerFavoriteSnapshot {
        try await connect()
        guard !itemID.isEmpty,
              !itemID.contains("/"),
              !itemID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else {
            throw SourceError.fileNotFound(itemID)
        }

        let _: EmptyContainer = try await requestJSON(
            isFavorite ? "star" : "unstar",
            query: [URLQueryItem(name: "id", value: itemID)]
        )
        let refreshed = try await fetchServerFavoriteSnapshot()
        guard refreshed.itemIDs.contains(itemID) == isFavorite else {
            throw SourceError.connectionFailed(String(localized: "server_favorite_refresh_mismatch"))
        }
        return refreshed
    }

    private func fetchServerFavoriteSnapshot() async throws -> ServerFavoriteSnapshot {
        let starred: Starred2Container = try await requestJSON("getStarred2")
        let playableSongs = (starred.starred2?.song ?? []).reduce(into: [String: Song]()) { songs, child in
            guard child.isVideo != true, songs[child.id] == nil else { return }
            songs[child.id] = buildSong(from: child)
        }
        return ServerFavoriteSnapshot(
            itemIDs: starred.starred2.map { SubsonicStarredStamp.oldestFirst($0.songIDs, stamps: $0.stamps) } ?? [],
            isComplete: (starred.starred2?.unreadableSongCount ?? 0) == 0,
            playableSongs: playableSongs
        )
    }

    // MARK: - Album / artist favorites

    func fetchServerCollectionFavorites() async throws -> [ServerCollectionFavorite] {
        try await connect()
        let starred: Starred2Container = try await requestJSON("getStarred2")
        // 专辑/艺人收藏按基线对账，缺一条会被当成服务端取消了收藏；读不全就整份不用。
        guard (starred.starred2?.unreadableCollectionCount ?? 0) == 0 else {
            throw SourceError.connectionFailed("Subsonic getStarred2 has unreadable album or artist entries")
        }
        let albums = (starred.starred2?.album ?? []).compactMap { album -> ServerCollectionFavorite? in
            let title = (album.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !album.id.isEmpty, !title.isEmpty else { return nil }
            return ServerCollectionFavorite(
                kind: .album,
                itemID: album.id,
                albumTitle: title,
                artistName: (album.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        let artists = (starred.starred2?.artist ?? []).compactMap { artist -> ServerCollectionFavorite? in
            let name = (artist.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let id = artist.id, !id.isEmpty, !name.isEmpty else { return nil }
            return ServerCollectionFavorite(kind: .artist, itemID: id, albumTitle: "", artistName: name)
        }
        return albums + artists
    }

    func serverCollectionMembership(songItemID: String) async throws -> ServerCollectionMembership {
        try Self.validateCollectionItemID(songItemID)
        try await connect()
        let container: GetSongContainer = try await requestJSON(
            "getSong", query: [URLQueryItem(name: "id", value: songItemID)]
        )
        guard let song = container.song else { throw SourceError.fileNotFound(songItemID) }
        var artists: [ServerArtistReference] = []
        var seen = Set<String>()
        func add(_ id: String?, _ name: String?) {
            guard let id, !id.isEmpty, let name, !name.isEmpty, seen.insert(id).inserted else { return }
            artists.append(ServerArtistReference(id: id, name: name))
        }
        for artist in (song.albumArtists ?? []) + (song.artists ?? []) { add(artist.id, artist.name) }
        add(song.artistId, song.artist)
        return ServerCollectionMembership(albumID: song.albumId, artists: artists)
    }

    func setServerCollectionFavorite(kind: LibraryFavoriteKind, itemID: String, isFavorite: Bool) async throws {
        try Self.validateCollectionItemID(itemID)
        try await connect()
        let parameter = kind == .album ? "albumId" : "artistId"
        let _: EmptyContainer = try await requestJSON(
            isFavorite ? "star" : "unstar",
            query: [URLQueryItem(name: parameter, value: itemID)]
        )
    }

    private static func validateCollectionItemID(_ itemID: String) throws {
        guard !itemID.isEmpty,
              !itemID.contains("/"),
              !itemID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else {
            throw SourceError.fileNotFound(itemID)
        }
    }

    // MARK: - Server ratings

    func fetchServerRating(itemID: String) async throws -> Int? {
        try Self.validateRatingItemID(itemID)
        try await connect()
        try Task.checkCancellation()
        let container: GetSongContainer = try await requestJSON(
            "getSong", query: [URLQueryItem(name: "id", value: itemID)]
        )
        guard let song = container.song, song.id == itemID,
              (0...5).contains(song.userRating ?? 0) else {
            throw SourceError.connectionFailed("Invalid Subsonic song rating response")
        }
        return song.userRating.flatMap { $0 == 0 ? nil : $0 }
    }

    func setServerRating(itemID: String, rating: Int?) async throws -> Int? {
        try Self.validateRatingItemID(itemID)
        guard rating.map({ (1...5).contains($0) }) ?? true else {
            throw SourceError.connectionFailed("Invalid Subsonic rating")
        }
        try await connect()
        try Task.checkCancellation()
        let _: EmptyContainer = try await requestJSON("setRating", query: [
            URLQueryItem(name: "id", value: itemID),
            URLQueryItem(name: "rating", value: String(rating ?? 0))
        ])
        let confirmed = try await fetchServerRating(itemID: itemID)
        guard confirmed == rating else {
            throw SourceError.connectionFailed("Subsonic rating confirmation mismatch")
        }
        return confirmed
    }

    // MARK: - Album ratings (#172)

    /// 只有打过分的专辑:Navidrome 的 `getAlbumList2?type=highest` 只列评分大于 0 的专辑。
    /// 列表里的专辑不带 `userRating` 时说明服务端不报专辑评分,返回 nil。
    func fetchRatedServerAlbums() async throws -> [String: Int]? {
        try await connect()
        var ratings: [String: Int] = [:]
        var offset = 0
        for _ in 0..<Self.maximumRatedAlbumPages {
            try Task.checkCancellation()
            let container: RatedAlbumListContainer = try await requestJSON(
                "getAlbumList2",
                query: [
                    URLQueryItem(name: "type", value: "highest"),
                    URLQueryItem(name: "size", value: String(Self.pageSize)),
                    URLQueryItem(name: "offset", value: String(offset))
                ]
            )
            guard let albums = container.albumList2.map({ $0.album ?? [] }) else {
                throw SourceError.connectionFailed("Subsonic getAlbumList2 response is missing albumList2")
            }
            for album in albums {
                guard let rating = album.userRating else { return nil }
                guard (0...5).contains(rating) else {
                    throw SourceError.connectionFailed("Invalid Subsonic album rating")
                }
                if rating > 0 { ratings[album.id] = rating }
            }
            offset += albums.count
            if albums.count < Self.pageSize { return ratings }
        }
        throw SourceError.connectionFailed("Subsonic rated album list exceeded the safety limit")
    }

    func fetchServerAlbumRating(albumID: String) async throws -> Int? {
        try Self.validateRatingItemID(albumID)
        try await connect()
        try Task.checkCancellation()
        let container: RatedAlbumContainer = try await requestJSON(
            "getAlbum", query: [URLQueryItem(name: "id", value: albumID)]
        )
        guard let album = container.album, album.id == albumID,
              (0...5).contains(album.userRating ?? 0) else {
            throw SourceError.connectionFailed("Invalid Subsonic album rating response")
        }
        return album.userRating.flatMap { $0 == 0 ? nil : $0 }
    }

    func setServerAlbumRating(albumID: String, rating: Int?) async throws -> Int? {
        try Self.validateRatingItemID(albumID)
        guard rating.map({ (1...5).contains($0) }) ?? true else {
            throw SourceError.connectionFailed("Invalid Subsonic rating")
        }
        try await connect()
        try Task.checkCancellation()
        let _: EmptyContainer = try await requestJSON("setRating", query: [
            URLQueryItem(name: "id", value: albumID),
            URLQueryItem(name: "rating", value: String(rating ?? 0))
        ])
        let confirmed = try await fetchServerAlbumRating(albumID: albumID)
        guard confirmed == rating else {
            throw SourceError.connectionFailed("Subsonic album rating confirmation mismatch")
        }
        return confirmed
    }

    private static func validateRatingItemID(_ itemID: String) throws {
        guard !itemID.isEmpty, itemID != ".", itemID != "..",
              !itemID.contains("/"),
              !itemID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw SourceError.fileNotFound(itemID)
        }
    }

    // MARK: - Internet radio

    /// `getInternetRadioStations` is part of Subsonic 1.9.0. Navidrome and
    /// Subsonic expose it directly; Airsonic supports the read endpoint while
    /// older compatible servers may not. Unsupported-method responses return
    /// nil so reconciliation preserves existing mirrors instead of treating
    /// an unavailable capability as an authoritative empty list.
    func fetchServerRadioStations() async throws -> ServerRadioStationSnapshot? {
        try await connect()
        let container: InternetRadioStationsContainer
        do {
            container = try await requestJSON("getInternetRadioStations")
        } catch {
            if Self.isInternetRadioAPIUnavailable(error) { return nil }
            throw error
        }

        let upstreamStations = container.internetRadioStations
            .flatMap(\.internetRadioStation) ?? []
        let stations = upstreamStations.map { station in
            let name = Self.cleaned(station.name, unknown: "") ?? station.id.value
            let format = station.streamURL.flatMap(URL.init(string:))
                .map { RadioStreamFormat.inferred(from: $0) } ?? .automatic
            return ServerRadioStation(
                id: station.id.value,
                name: name,
                streamURL: station.streamURL,
                homepageURL: station.homePageURL,
                coverArtReference: station.coverArt.flatMap { coverArtURLString(for: $0) },
                streamFormat: format
            )
        }
        return ServerRadioStationSnapshot(stations: stations)
    }

    // MARK: - Similar songs (Song Radio)

    nonisolated func serverSongID(for path: String) -> String? {
        let last = (path as NSString).lastPathComponent
        guard !last.isEmpty else { return nil }
        return (last as NSString).deletingPathExtension
    }

    /// 优先调用 OpenSubsonic / Subsonic ID3 接口 `getSimilarSongs2`，若无结果或旧服务端不支持则回退 `getSimilarSongs`。
    func fetchSimilarSongIDs(for path: String, limit: Int) async throws -> [String] {
        guard let seedID = songID(from: path), !seedID.isEmpty, limit > 0 else { return [] }
        try await connect()
        let count = String(max(1, min(limit, 100)))
        let query = [
            URLQueryItem(name: "id", value: seedID),
            URLQueryItem(name: "count", value: count),
        ]

        var rawIDs: [String] = []
        do {
            let v2: SimilarSongs2Container = try await requestJSON("getSimilarSongs2", query: query)
            rawIDs = (v2.similarSongs2?.song ?? []).map(\.id)
        } catch {
            // 部分旧版 Subsonic 服务端只实现 getSimilarSongs，继续回退尝试。
        }
        if rawIDs.isEmpty {
            if let v1: SimilarSongsContainer = try? await requestJSON("getSimilarSongs", query: query) {
                rawIDs = (v1.similarSongs?.song ?? []).map(\.id)
            }
        }
        var seen: Set<String> = [seedID]
        return rawIDs.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    // MARK: - Song construction

    private func buildSong(
        from child: SubsonicChild,
        album: AlbumSummary? = nil,
        recordsCatalogObservation: Bool = false
    ) -> Song {
        if recordsCatalogObservation {
            observedServerRatings[child.id] = min(max(child.userRating ?? 0, 0), 5)
            if let albumID = child.albumId ?? album?.id, !albumID.isEmpty {
                let sharedAlbumID: String
                if albumID.utf8.count > 15 {
                    if let cached = observedAlbumIDPool[albumID] {
                        sharedAlbumID = cached
                    } else {
                        observedAlbumIDPool[albumID] = albumID
                        sharedAlbumID = albumID
                    }
                } else {
                    sharedAlbumID = albumID
                }
                observedSongAlbumIDs[child.id] = sharedAlbumID
            }
        }
        let identity = resolvedSongIdentity(for: child)
        let coverArtID = child.coverArt ?? album?.coverArt
        let created = child.created.flatMap(Self.parseDate)
        let added = created.map(ServerSongCatalogMergePolicy.normalizedAddedDate)
        let catalogAlbum = (child.albumId ?? album?.id).flatMap { catalogAlbums[$0] }
        let albumCreated = album?.created.flatMap(Self.parseCatalogDate) ?? catalogAlbum?.created
        let releaseType = album?.releaseTypes?.value ?? catalogAlbum?.releaseType
        let albumVersion = album?.version?.value ?? catalogAlbum?.version ?? child.version?.value

        // 单曲艺术家常缺标签 → Subsonic 返回 "[Unknown Artist]" 占位; 回退到
        // 专辑艺术家。真正全空的归一成 nil, 让 Primuse 走自己的"未知"处理,
        // 而不是显示字面量 "[Unknown Artist]"。专辑名同理。
        let sourceArtistNames = Self.distinctArtistNames(from: child.artists)
        var sourceCredits = child.artists?.compactMap {
            TrackArtistCredit(sourceArtistID: $0.id, name: Self.cleaned($0.name, unknown: "[Unknown Artist]"))
        } ?? []
        if sourceCredits.isEmpty, let primary = TrackArtistCredit(sourceArtistID: child.artistId,
            name: Self.cleaned(child.artist, unknown: "[Unknown Artist]")) { sourceCredits = [primary] }
        let artist = Self.cleaned(child.displayArtist, unknown: "[Unknown Artist]")
            ?? (sourceArtistNames.count > 1
                ? sourceArtistNames.joined(separator: "; ")
                : sourceArtistNames.first)
            ?? Self.cleaned(child.artist, unknown: "[Unknown Artist]")
            ?? Self.cleaned(album?.artist, unknown: "[Unknown Artist]")
        let albumTitle = Self.cleaned(child.album, unknown: "[Unknown Album]")
            ?? Self.cleaned(album?.name, unknown: "[Unknown Album]")
        let childAlbumArtistNames = Self.distinctArtistNames(from: child.albumArtists)
        let joinedAlbumArtists: String? = childAlbumArtistNames.isEmpty
            ? nil
            : Self.cleaned(childAlbumArtistNames.joined(separator: ", "), unknown: "[Unknown Artist]")
        let taggedAlbumArtist = Self.cleaned(child.displayAlbumArtist, unknown: "[Unknown Artist]") ?? joinedAlbumArtists
        let serverAlbumArtistNames: [String] = {
            let fromAlbum = Self.distinctArtistNames(from: album?.artists)
            return fromAlbum.isEmpty ? (catalogAlbum?.artists ?? []) : fromAlbum
        }()
        let serverAlbumArtist = Self.cleaned(album?.artist, unknown: "[Unknown Artist]")
            ?? child.albumId.flatMap { catalogAlbums[$0]?.artist ?? provisionalAlbumArtists[$0] }
        if recordsCatalogObservation, let id = child.albumId, provisionalAlbumArtists[id] == nil {
            provisionalAlbumArtists[id] = taggedAlbumArtist ?? artist
        }
        let albumArtist = AlbumGroupingPolicy.resolvedAlbumArtistName(
            albumArtistName: AlbumGroupingPolicy.serverCatalogAlbumArtistName(
                trackAlbumArtistName: taggedAlbumArtist,
                serverAlbumArtistName: serverAlbumArtist,
                trackArtistName: artist
            ),
            trackArtistName: artist
        )
        let sourceAlbumArtistNames: [String]? = {
            guard let albumArtist else { return nil }
            if let taggedAlbumArtist, albumArtist.caseInsensitiveCompare(taggedAlbumArtist) == .orderedSame {
                if childAlbumArtistNames.count > 1 { return childAlbumArtistNames }
                if let serverAlbumArtist,
                   albumArtist.caseInsensitiveCompare(serverAlbumArtist) == .orderedSame,
                   serverAlbumArtistNames.count > 1 {
                    return serverAlbumArtistNames
                }
                return nil
            }
            if let serverAlbumArtist, albumArtist.caseInsensitiveCompare(serverAlbumArtist) == .orderedSame {
                return serverAlbumArtistNames.count > 1 ? serverAlbumArtistNames : nil
            }
            return nil
        }()

        return Song(
            id: identity.id,
            title: child.title ?? "Unknown",
            albumID: child.albumId,
            artistID: child.artistId,
            albumTitle: albumTitle,
            artistName: artist,
            sourceArtistNames: sourceArtistNames.isEmpty ? sourceCredits.first.map { [$0.name] } : sourceArtistNames,
            albumArtistName: albumArtist,
            trackNumber: child.track,
            discNumber: child.discNumber,
            duration: TimeInterval(child.duration ?? 0),
            fileFormat: identity.format,
            filePath: identity.relativePath,
            sourceID: sourceID,
            fileSize: child.size ?? 0,
            bitRate: child.bitRate,
            sampleRate: child.samplingRate,
            bitDepth: child.bitDepth,
            genre: identity.genre,
            year: child.year,
            lastModified: created,
            dateAdded: added ?? Date(),
            serverPlayCount: child.playCount,
            coverArtFileName: coverArtID.flatMap { coverArtURLString(for: $0) },
            artistArtworkFileName: (child.artists?.first?.id ?? child.artistId)
                .flatMap { artistArtworkReference(for: $0) },
            replayGainTrackGain: child.replayGain?.trackGain,
            replayGainTrackPeak: child.replayGain?.trackPeak,
            replayGainAlbumGain: child.replayGain?.albumGain,
            replayGainAlbumPeak: child.replayGain?.albumPeak,
            serverLibraryID: (!overlappingAlbumLibraries ? (child.albumId ?? album?.id).flatMap { catalogAlbums[$0]?.libraryID } : nil)
                ?? libraryScope?.libraryID(forAlbumID: child.albumId ?? album?.id),
            // 接口不给编码;码率高过任何有损编码的才在这里认作无损,其余留给读文件头。
            audioCodec: ContainerAudioCodecPolicy.codec(
                catalogBitRateKbps: child.bitRate,
                sampleRate: child.samplingRate,
                channelCount: child.channelCount,
                container: identity.format
            ),
            serverDateAdded: added,
            serverAlbumDateAdded: albumCreated,
            contentMetadata: SongContentMetadata.filling(releaseType: releaseType, albumVersion: albumVersion,
                artistCredits: sourceCredits.isEmpty ? nil : sourceCredits, into: nil),
            serverCatalogAlbum: (child.albumId ?? album?.id).map { ServerCatalogAlbumReference(id: $0, taggedArtist: taggedAlbumArtist) },
            isExternal: child.isExternal,
            serverFilePath: child.path,
            sourceAlbumArtistNames: sourceAlbumArtistNames
        )
    }

    private static func distinctArtistNames(from artists: [SubsonicArtistID3]?) -> [String] {
        artists?.compactMap {
            cleaned($0.name, unknown: "[Unknown Artist]")
        }.reduce(into: [String]()) { result, name in
            guard !result.contains(where: {
                $0.caseInsensitiveCompare(name) == .orderedSame
            }) else { return }
            result.append(name)
        } ?? []
    }

    private func libraryFolderLocation(
        for child: SubsonicChild,
        album: AlbumSummary? = nil
    ) -> ConnectorLibraryFolderLocation {
        let displayAlbumArtist = Self.cleaned(
            child.displayAlbumArtist,
            unknown: "[Unknown Artist]"
        )
        let albumArtistNames = child.albumArtists?.compactMap {
            Self.cleaned($0.name, unknown: "[Unknown Artist]")
        } ?? []
        let trackArtistName = Self.cleaned(child.displayArtist, unknown: "[Unknown Artist]")
            ?? Self.cleaned(child.artist, unknown: "[Unknown Artist]")
        let albumSummaryArtist = Self.cleaned(album?.artist, unknown: "[Unknown Artist]")
        let artistName = displayAlbumArtist
            ?? (albumArtistNames.isEmpty ? nil : albumArtistNames.joined(separator: ", "))
            ?? albumSummaryArtist
            ?? trackArtistName
        let albumName = Self.cleaned(child.album, unknown: "[Unknown Album]")
            ?? Self.cleaned(album?.name, unknown: "[Unknown Album]")
        var fallback: [ConnectorLibraryFolderComponent] = []
        if let artistName {
            let artistIdentity: String
            if displayAlbumArtist != nil {
                let matchingID = child.albumArtists?.first { candidate in
                    guard let name = Self.cleaned(candidate.name, unknown: "[Unknown Artist]") else {
                        return false
                    }
                    return name.caseInsensitiveCompare(artistName) == .orderedSame
                }?.id
                let identity = matchingID
                    ?? ConnectorLibraryFolderHierarchy.stableNameIdentity(artistName)
                artistIdentity = "album-artist:\(identity)"
            } else if !albumArtistNames.isEmpty {
                let identities = child.albumArtists?.compactMap { candidate -> String? in
                    guard let name = Self.cleaned(candidate.name, unknown: "[Unknown Artist]") else {
                        return nil
                    }
                    return candidate.id.map { "id:\($0)" }
                        ?? "name:\(ConnectorLibraryFolderHierarchy.stableNameIdentity(name))"
                } ?? []
                artistIdentity = "album-artists:\(identities.joined(separator: ":"))"
            } else if albumSummaryArtist != nil {
                artistIdentity = "album-artist-name:\(ConnectorLibraryFolderHierarchy.stableNameIdentity(artistName))"
            } else {
                let identity = child.artistId
                    ?? ConnectorLibraryFolderHierarchy.stableNameIdentity(artistName)
                artistIdentity = "track-artist:\(identity)"
            }
            fallback.append(
                ConnectorLibraryFolderComponent(
                    stableID: artistIdentity,
                    displayName: artistName
                )
            )
        }
        if let albumName {
            fallback.append(
                ConnectorLibraryFolderComponent(
                    stableID: "album:\(child.albumId ?? album?.id ?? albumName)",
                    displayName: albumName
                )
            )
        }
        return ConnectorLibraryFolderHierarchy.location(
            rootStableID: "\(sourceType.rawValue):library",
            rootDisplayName: sourceType.displayName,
            providerFilePath: child.path,
            acceptsProviderRelativePath: true,
            fallbackComponents: fallback
        )
    }

    /// 封面引用只存稳定标识(`subsonic-cover/<coverArtID>`), 不把鉴权凭据
    /// (token=md5(password+salt) 与 salt)写进曲库快照 —— 凭据持久化落盘对
    /// Subsonic 服务端等价于完整账号, 且密码更换后旧 token 失效会让封面永久
    /// 加载失败。实时 URL 由 `imageURL(for:)` 在取图时用当前凭据现拼。
    ///
    /// 标识里带 `/`(避开 CachedArtworkView 把无 `/` 引用当作本地旧哈希文件名),
    /// 又不含 `://`(避开把它当成可直接下载的完整 URL), 因此走 connector 的
    /// `imageURL(for:)` 重新签发。
    private func coverArtURLString(for coverArtID: String) -> String? {
        Self.coverRefPrefix + coverArtID
    }

    private static let coverRefPrefix = "subsonic-cover/"
    private static let artistRefPrefix = "subsonic-artist/"

    private func artistArtworkReference(for artistID: String) -> String? {
        guard !artistID.isEmpty else { return nil }
        return Self.artistRefPrefix + artistID
    }

    /// 取图层经 SourceManager.imageURL 回调 —— 把封面引用还原成带当前凭据的
    /// 实时 getCoverArt URL。同样兜底处理历史上落盘的完整 URL(老快照里直接
    /// 存了 https://.../getCoverArt 的情况), 直接放行。
    func fetchArtworkData(
        for reference: String, maximumBytes: Int, purpose: ArtworkFetchPurpose
    ) async throws -> Data? {
        guard maximumBytes > 0 else { return nil }
        guard let request = SubsonicArtistArtworkRequest.resolve(reference) else {
            let preferredURL = purpose == .fullResolution
                ? try await fullResolutionArtworkURL(for: reference) : nil
            return try await defaultArtworkData(
                for: reference, maximumBytes: maximumBytes, purpose: purpose, preferredURL: preferredURL
            )
        }
        try await connect()
        let context = try await resolveArtistArtworkContext(request)
        guard let artistID = context.id else { return nil }
        if let data = try await artistImageData(id: artistID, maximumBytes: maximumBytes, purpose: purpose) { return data }

        // Borrow artwork only from a single credited album artist on an album
        // whose tracks all credit this artist. Compilation/guest credits do not
        // establish that relationship, and never change either artist identity.
        let song: SubsonicChild?
        if let known = context.song { song = known }
        else if let path = request.songPath, let id = songID(from: path) {
            let response: GetSongContainer = try await requestJSON("getSong", query: [URLQueryItem(name: "id", value: id)])
            song = response.song
        } else { song = nil }
        guard let song, creditIDs(song) == [artistID],
              let candidates = song.albumArtists, candidates.count == 1,
              let candidate = candidates.first, let fallbackID = candidate.id, fallbackID != artistID,
              let name = candidate.name, !PlaceholderArtistPolicy.isPlaceholder(name),
              let albumID = song.albumId else { return nil }
        let response: AlbumContainer = try await requestJSON("getAlbum", query: [URLQueryItem(name: "id", value: albumID)])
        guard let album = response.album, album.isCompilation != true,
              album.artistId == fallbackID,
              let songs = album.song, !songs.isEmpty,
              songs.allSatisfy({ creditIDs($0) == [artistID] }) else { return nil }
        pdiag("🖼️ Subsonic artist artwork fallback artist=\(artistID) albumArtist=\(fallbackID)")
        return try await artistImageData(id: fallbackID, maximumBytes: maximumBytes, purpose: purpose)
    }

    private func creditIDs(_ song: SubsonicChild) -> Set<String> {
        let ids = song.artists?.compactMap(\.id).filter { !$0.isEmpty } ?? []
        return Set(ids.isEmpty ? [song.artistId].compactMap { $0 } : ids)
    }

    private func resolveArtistArtworkContext(
        _ request: SubsonicArtistArtworkRequest
    ) async throws -> (id: String?, song: SubsonicChild?) {
        if let id = request.artistID { return (id, nil) }
        guard let path = request.songPath, let id = songID(from: path),
              let name = request.artistName else { return (nil, nil) }
        let response: GetSongContainer = try await requestJSON("getSong", query: [URLQueryItem(name: "id", value: id)])
        guard let song = response.song else { return (nil, nil) }
        let key = ArtistIdentityPolicy.groupingKey(name)
        let matches = ((song.artists ?? []) + (song.albumArtists ?? [])).filter {
            $0.name.map { ArtistIdentityPolicy.groupingKey($0) == key } == true
        }
        let ids = Set(matches.compactMap(\.id).filter { !$0.isEmpty })
        return (ids.count == 1 ? ids.first : nil, song)
    }

    private func artistImageData(id: String, maximumBytes: Int, purpose: ArtworkFetchPurpose) async throws -> Data? {
        let pixels = purpose == .thumbnail ? SubsonicArtworkPolicy.thumbnailPixels : SubsonicArtworkPolicy.fullResolutionPixels
        let response: ArtistContainer = try await requestJSON("getArtist", query: [URLQueryItem(name: "id", value: id)])
        var visited: Set<URL> = []
        let cover = response.artist?.coverArt.flatMap { id in
            id.isEmpty ? nil : buildRESTURL(method: "getCoverArt", query: [
                URLQueryItem(name: "id", value: id), URLQueryItem(name: "size", value: String(pixels))
            ])
        }
        for url in [cover, response.artist?.artistImageURL.flatMap(URL.init(string:))].compactMap({ $0 }) {
            guard visited.insert(url).inserted else { continue }
            if let data = try await readArtistImage(url, maximumBytes: maximumBytes) { return data }
        }
        let info: ArtistInfoContainer? = try? await requestJSON("getArtistInfo2", query: [
            URLQueryItem(name: "id", value: id), URLQueryItem(name: "count", value: "0")
        ])
        try Task.checkCancellation()
        // Known medium/small renditions are provisional thumbnail fallbacks,
        // not evidence that a detail-sized request succeeded.
        let infoImages = purpose == .thumbnail
            ? [info?.artistInfo2?.largeImageUrl, info?.artistInfo2?.mediumImageUrl, info?.artistInfo2?.smallImageUrl]
            : [info?.artistInfo2?.largeImageUrl]
        for value in infoImages {
            guard let url = value.flatMap(URL.init(string:)), visited.insert(url).inserted else { continue }
            if let data = try await readArtistImage(url, maximumBytes: maximumBytes) { return data }
        }
        // Navidrome can omit both fields until the first artwork request has
        // populated its image index. Its own artist artwork key works then.
        if sourceType == .navidrome,
           let url = buildRESTURL(method: "getCoverArt", query: [
            URLQueryItem(name: "id", value: "ar-" + id), URLQueryItem(name: "size", value: String(pixels))
           ]), visited.insert(url).inserted {
            return try await readArtistImage(url, maximumBytes: maximumBytes)
        }
        return nil
    }

    /// 服务器替这位艺人 / 这张专辑存着的简介(Navidrome 从 Last.fm 或插件抓来的):艺人是
    /// `getArtistInfo2` 的 biography,专辑是 `getAlbumInfo2` 的 notes,原样返回(可能带 HTML)。
    /// 只读:Subsonic 接口没有写简介的地方。艺人按名字在这首歌的艺人里认,合唱的歌不会拿成别人的简介。
    func serverInsightOverview(
        _ kind: LibraryInsightKind,
        subjectName: String,
        for song: Song
    ) async throws -> String? {
        try await connect()
        switch kind {
        case .artist:
            let context = try await resolveArtistArtworkContext(
                SubsonicArtistArtworkRequest(artistID: nil, artistName: subjectName, songPath: song.filePath)
            )
            var artistID = context.id
            // 老一些的服务器不给 artists / albumArtists:歌的主艺人名字对得上也算。
            if artistID == nil, let child = context.song, let id = child.artistId, !id.isEmpty,
               let name = child.artist,
               ArtistIdentityPolicy.groupingKey(name) == ArtistIdentityPolicy.groupingKey(subjectName) {
                artistID = id
            }
            guard let artistID else { return nil }
            let info: ArtistInfoContainer = try await requestJSON("getArtistInfo2", query: [
                URLQueryItem(name: "id", value: artistID), URLQueryItem(name: "count", value: "0")
            ])
            return info.artistInfo2?.biography
        case .album:
            guard let id = songID(from: song.filePath) else { return nil }
            let response: GetSongContainer = try await requestJSON("getSong", query: [URLQueryItem(name: "id", value: id)])
            guard let albumID = response.song?.albumId, !albumID.isEmpty else { return nil }
            let info: AlbumInfoContainer = try await requestJSON("getAlbumInfo2", query: [
                URLQueryItem(name: "id", value: albumID)
            ])
            return info.albumInfo?.notes
        }
    }

    private func readArtistImage(_ url: URL, maximumBytes: Int) async throws -> Data? {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        let (data, response) = try await TrustedHTTPTransport.data(for: request, session: session, maxBytes: maximumBytes)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              !data.isEmpty, SourceArtworkDataValidator.isRecognizedImage(data),
              !SourceArtworkDataValidator.isDefaultArtistPlaceholder(data) else { return nil }
        return data
    }

    func imageURL(for path: String) async throws -> URL? {
        if let request = SubsonicArtistArtworkRequest.resolve(path), !path.hasPrefix(Self.artistRefPrefix) {
            try await connect()
            guard let id = try await resolveArtistArtworkContext(request).id else { return nil }
            return try await imageURL(for: Self.artistRefPrefix + id)
        }
        if path.hasPrefix(Self.artistRefPrefix) {
            try await connect()
            let artistID = String(path.dropFirst(Self.artistRefPrefix.count))
            guard !artistID.isEmpty else { return nil }
            let container: ArtistContainer = try await requestJSON(
                "getArtist",
                query: [URLQueryItem(name: "id", value: artistID)]
            )
            if let coverArtID = container.artist?.coverArt, !coverArtID.isEmpty {
                return buildRESTURL(
                    method: "getCoverArt",
                    query: [
                        URLQueryItem(name: "id", value: coverArtID),
                        URLQueryItem(name: "size", value: "480")
                    ]
                )
            }
            if let imageURL = container.artist?.artistImageURL, !imageURL.isEmpty {
                return URL(string: imageURL)
            }
            return nil
        }
        if path.hasPrefix(Self.coverRefPrefix) {
            try await connect()
            let coverArtID = String(path.dropFirst(Self.coverRefPrefix.count))
            guard !coverArtID.isEmpty else { return nil }
            return buildRESTURL(
                method: "getCoverArt",
                query: [
                    URLQueryItem(name: "id", value: coverArtID),
                    URLQueryItem(name: "size", value: "480")
                ]
            )
        }
        // 老快照里持久化的完整 getCoverArt URL 可能带着扫描时的 LAN
        // 主机和旧 token。提取稳定 cover id，再用当前路线与凭据重签。
        if let legacyURL = URL(string: path),
           legacyURL.scheme != nil,
           legacyURL.path.lowercased().contains("/rest/getcoverart"),
           let coverArtID = URLComponents(
            url: legacyURL,
            resolvingAgainstBaseURL: false
           )?.queryItems?.first(where: { $0.name.caseInsensitiveCompare("id") == .orderedSame })?.value,
           coverArtID.isEmpty == false {
            try await connect()
            return buildRESTURL(
                method: "getCoverArt",
                query: [
                    URLQueryItem(name: "id", value: coverArtID),
                    URLQueryItem(name: "size", value: "480")
                ]
            )
        }
        if path.contains("://") { return URL(string: path) }
        return nil
    }

    func fullResolutionArtworkURL(for reference: String) async throws -> URL? {
        guard SubsonicArtworkPolicy.coverArtID(reference: reference) != nil,
              let url = try await imageURL(for: reference),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        var query = components.queryItems ?? []
        query.removeAll { $0.name.caseInsensitiveCompare("size") == .orderedSame }
        query.append(URLQueryItem(name: "size", value: String(SubsonicArtworkPolicy.fullResolutionPixels)))
        components.queryItems = query
        return components.url
    }

    /// OpenSubsonic's optional `size` query may resize or transcode artwork.
    /// Dynamic hero artwork therefore requests the source object without that
    /// parameter, while ordinary list/grid loads keep using the bounded 480px
    /// thumbnail above.
    func originalArtworkURL(for path: String) async throws -> URL? {
        let coverArtID: String?
        if path.hasPrefix(Self.coverRefPrefix) {
            coverArtID = String(path.dropFirst(Self.coverRefPrefix.count))
        } else if let legacyURL = URL(string: path),
                  legacyURL.scheme != nil,
                  legacyURL.path.lowercased().contains("/rest/getcoverart") {
            coverArtID = URLComponents(
                url: legacyURL,
                resolvingAgainstBaseURL: false
            )?.queryItems?.first(where: {
                $0.name.caseInsensitiveCompare("id") == .orderedSame
            })?.value
        } else {
            coverArtID = nil
        }

        if let coverArtID, !coverArtID.isEmpty {
            try await connect()
            return buildRESTURL(
                method: "getCoverArt",
                query: [URLQueryItem(name: "id", value: coverArtID)]
            )
        }
        if path.contains("://") { return URL(string: path) }
        return nil
    }

    // MARK: - HTTP / JSON plumbing

    private static func isReadOnlyRESTMethod(_ method: String) -> Bool {
        method.hasPrefix("get") || ["ping", "search", "search2", "search3"].contains(method)
    }

    private func responseJSON<C: SubsonicResponseContainer>(
        _ method: String,
        query: [URLQueryItem] = []
    ) async throws -> C {
        let startedAt = Date()
        do {
            return try await performResponseJSON(method, query: query)
        } catch {
            if !OperationCancellationPolicy.isCancellation(error) {
                let failure = error as NSError
                let paging = query.filter {
                    ["songCount", "songOffset", "albumCount", "albumOffset", "size", "offset"].contains($0.name)
                }.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: " ")
                plog("Subsonic request failed source=\(sourceID.prefix(8)) method=\(method) \(paging) elapsedMS=\(Int(Date().timeIntervalSince(startedAt) * 1000)) error=\(failure.domain):\(failure.code)")
            }
            throw error
        }
    }

    private func performResponseJSON<C: SubsonicResponseContainer>(
        _ method: String,
        query: [URLQueryItem]
    ) async throws -> C {
        guard let url = buildRESTURL(method: method, query: query) else {
            throw SourceError.connectionFailed("Invalid URL for \(method)")
        }
        let data: Data
        let response: URLResponse
        if Self.isReadOnlyRESTMethod(method) {
            let executor = ServerRequestScheduler.shared.executor(baseURL: baseURL, account: "subsonic:" + username)
            do {
                (data, response) = try await executor.execute(replay: .idempotent) { [session] in
                    try await TrustedHTTPTransport.data(from: url, session: session)
                }
            } catch let failure as HTTPResponseFailure {
                if failure.isRateLimited || failure.retryAfter != nil { throw failure }
                if [401, 403, 404, 405, 410, 501].contains(failure.statusCode) {
                    throw SubsonicHTTPStatusError(statusCode: failure.statusCode, failure: failure)
                }
                throw failure
            }
        } else {
            // Several Subsonic mutations use GET. Never infer replay safety
            // from the HTTP verb or change their existing confirmation flow.
            (data, response) = try await TrustedHTTPTransport.data(from: url, session: session)
        }
        try validateHTTPStatus(response)
        return try Self.decodedResponse(data)
    }

    private static func decodedResponse<C: SubsonicResponseContainer>(_ data: Data) throws -> C {
        let decoder = JSONDecoder()
        let envelope: Envelope<C>
        do {
            envelope = try decoder.decode(Envelope<C>.self, from: data)
        } catch {
            let normalized = try SubsonicResponseCompatibility.normalizedJSONData(data)
            envelope = try decoder.decode(Envelope<C>.self, from: normalized)
        }
        return envelope.subsonicResponse
    }

    private func requestJSON<C: SubsonicResponseContainer>(_ method: String, query: [URLQueryItem] = []) async throws -> C {
        let container: C
        do {
            container = try await responseJSON(method, query: query)
        } catch let statusError as SubsonicHTTPStatusError {
            if [401, 403].contains(statusError.statusCode) { throw SourceError.authenticationFailed }
            if let failure = statusError.failure { throw failure }
            throw SourceError.connectionFailed("HTTP \(statusError.statusCode)")
        }
        // Subsonic 应用层错误常以 HTTP 200 + status:"failed" 返回。统一在此校验
        // envelope, status != "ok" 时抛错 —— 否则扫描会把 failed 当作"空结果"
        // 静默结束, 触发 ConnectorScanner 的 prune 把整源曲库清空。
        guard container.status == "ok" else {
            if let errorCode = container.error?.code,
               SubsonicResponseCompatibility.shouldRetryWithEncodedPassword(
                   errorCode: errorCode,
                   alreadyUsingEncodedPassword: usesEncodedPassword
               ) {
                throw SubsonicCompatibilityError.tokenAuthenticationUnsupported
            }
            throw Self.error(from: container.error)
        }
        return container
    }

    private func validateHTTPStatus(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw SourceError.connectionFailed("Invalid server response")
        }
        guard (200...299).contains(http.statusCode) else {
            throw SubsonicHTTPStatusError(statusCode: http.statusCode)
        }
    }

    private func validate(_ response: URLResponse) throws {
        do {
            try validateHTTPStatus(response)
        } catch let statusError as SubsonicHTTPStatusError {
            if statusError.statusCode == 401 || statusError.statusCode == 403 {
                throw SourceError.authenticationFailed
            }
            throw SourceError.connectionFailed("HTTP \(statusError.statusCode)")
        }
    }

    /// 构造 `{baseURL}/rest/{method}.view?<auth>&<query>`。`.view` 后缀
    /// 在整个 Subsonic 家族通用(Navidrome 会自动剥离)。
    private func buildRESTURL(method: String, query: [URLQueryItem]) -> URL? {
        let url = ProxyPrefixedBasePathPolicy.appending("rest/\(method).view", to: baseURL)
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.queryItems = authQueryItems() + query
        return FormSafeQueryURLBuilder.url(from: components)
    }

    private func authQueryItems() -> [URLQueryItem] {
        var items = [
            URLQueryItem(name: "u", value: username),
        ]
        if usesEncodedPassword {
            items.append(URLQueryItem(name: "p", value: "enc:\(encodedPassword)"))
        } else {
            items.append(URLQueryItem(name: "t", value: token))
            items.append(URLQueryItem(name: "s", value: salt))
        }
        items.append(URLQueryItem(name: "v", value: apiVersion))
        items.append(URLQueryItem(name: "c", value: Self.clientName))
        items.append(URLQueryItem(name: "f", value: "json"))
        return items
    }

    private func songID(from path: String) -> String? {
        let last = (path as NSString).lastPathComponent
        guard last.isEmpty == false else { return nil }
        return (last as NSString).deletingPathExtension
    }

    // MARK: - Static helpers

    /// 本地 SFBAudioEngine 解不了, 需要服务端转码的格式。SFB 已支持
    /// FLAC/MP3/AAC/ALAC/WAV/AIFF/APE/DSD/Opus/Vorbis/WavPack 等, 实际只剩 WMA。
    static func requiresServerTranscode(_ format: AudioFormat) -> Bool {
        format == .wma
    }

    private static func makeBaseURL(host: String, port: Int?, useSsl: Bool, basePath: String?) -> URL {
        let rawHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let scheme = useSsl ? "https" : "http"
        let url = NetworkURLBuilder.baseURL(host: rawHost, scheme: scheme, port: port)
            ?? URL(string: "\(scheme)://localhost")!
        // 反代前缀(`https://proxy/https://nav:4533`)必须逐字接上去: 逐段
        // appendPathComponent 会把 `//` 折成 `/`、把 `https:` 转义成 `https%3A`。
        return ProxyPrefixedBasePathPolicy.appending(basePath, to: url)
    }

    /// 去掉空白; 空串或 Navidrome 占位符(如 "[Unknown Artist]")视作"无值"返回 nil。
    private static func cleaned(_ value: String?, unknown: String) -> String? {
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !v.isEmpty, v != unknown else { return nil }
        return v
    }

    private static func randomSalt() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    private static func md5Hex(_ value: String) -> String {
        Insecure.MD5.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func hexEncoded(_ value: String) -> String {
        value.utf8.map { String(format: "%02x", $0) }.joined()
    }

    private static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func parseDate(_ value: String) -> Date? {
        SubsonicCatalogDateParser.shared.date(from: value)
    }

    private static func parseCatalogDate(_ value: String) -> Date? {
        parseDate(value).map(ServerSongCatalogMergePolicy.normalizedAddedDate)
    }

    private static func scanStatus(from container: ScanStatusContainer) -> ServerCatalogScanStatus {
        ServerCatalogScanStatus(
            isScanning: container.scanStatus?.scanning ?? false,
            itemCount: container.scanStatus?.count,
            lastCompletedScanAt: container.scanStatus?.lastScan.flatMap(parseDate)
        )
    }

    private static func rejectFailedServerScan(
        _ status: SubsonicScanStatus?
    ) throws {
        guard let detail = status?.error?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !detail.isEmpty else { return }
        throw SourceError.connectionFailed("Navidrome server scan failed: \(detail)")
    }

    private static func mediaResponseError(in data: Data) -> SourceError? {
        mediaResponseFailure(in: data).map { error(from: $0.error) }
    }

    /// 媒体接口回的 Subsonic 失败包(JSON 或 XML, status="failed"), 连同错误码。
    private static func mediaResponseFailure(in data: Data) -> SubsonicMediaFailure? {
        let prefix = Data(data.prefix(64 * 1024))
        if let envelope = try? JSONDecoder().decode(Envelope<EmptyContainer>.self, from: prefix),
           envelope.subsonicResponse.status == "failed" {
            return SubsonicMediaFailure(error: envelope.subsonicResponse.error)
        }
        guard let text = String(data: prefix, encoding: .utf8),
              text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
                .hasPrefix("<"),
              text.range(of: "<!DOCTYPE", options: .caseInsensitive) == nil else { return nil }
        let delegate = SubsonicMediaErrorXMLParser()
        let parser = XMLParser(data: prefix)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = delegate
        guard parser.parse(), delegate.status == "failed" else { return nil }
        return SubsonicMediaFailure(error: delegate.error)
    }

    private static func error(from error: SubsonicError?) -> SourceError {
        guard let error else { return .connectionFailed("Subsonic request failed") }
        if error.code == 40 || error.code == 41 { return .authenticationFailed }
        return .connectionFailed(error.message ?? "Subsonic error \(error.code)")
    }

    private static func isDirectCatalogUnavailable(_ message: String) -> Bool {
        let normalized = message.lowercased()
        return normalized == "http 404"
            || normalized == "http 405"
            || normalized == "http 410"
            || normalized == "http 501"
            || normalized.contains("not found")
            || normalized.contains("not implemented")
            || normalized.contains("unknown api")
            || normalized.contains("unknown method")
    }

    private static func isInternetRadioAPIUnavailable(_ error: Error) -> Bool {
        if let failure = error as? HTTPResponseFailure {
            return [404, 405, 501].contains(failure.statusCode) &&
                failure.retryAfter == nil && !failure.isRateLimited
        }
        let message: String
        if let sourceError = error as? SourceError,
           case .connectionFailed(let detail) = sourceError {
            message = detail
        } else {
            message = error.localizedDescription
        }
        let normalized = message.lowercased()
        return normalized == "http 404"
            || normalized == "http 405"
            || normalized == "http 501"
            || normalized.contains("not found")
            || normalized.contains("not implemented")
            || normalized.contains("unknown api")
            || normalized.contains("unknown method")
            || normalized.contains("unsupported method")
    }

    private static func isServerScanAPIUnavailable(_ message: String) -> Bool {
        let normalized = message.lowercased()
        return normalized == "http 404"
            || normalized == "http 405"
            || normalized == "http 410"
            || normalized == "http 501"
            || normalized.contains("not found")
            || normalized.contains("not implemented")
            || normalized.contains("unknown api")
            || normalized.contains("unknown method")
            || normalized.contains("unsupported method")
    }

    private static func mediaSharingAvailability(
        httpStatus: Int
    ) throws -> ServerMediaSharingAvailability {
        switch httpStatus {
        case 401:
            throw SourceError.authenticationFailed
        case 403:
            return .permissionDenied
        case 404, 405, 410, 501:
            return .unsupported
        default:
            throw SourceError.connectionFailed("HTTP \(httpStatus)")
        }
    }

    private static func mediaSharingAvailability(
        status: String,
        error: SubsonicError?
    ) throws -> ServerMediaSharingAvailability {
        if status == "ok" {
            return .available(.openSubsonic)
        }
        if error?.code == 40 || error?.code == 41 {
            throw SourceError.authenticationFailed
        }
        let message = error?.message ?? ""
        if isMediaSharingAPIUnavailable(message) {
            return .unsupported
        }
        if error?.code == 50 {
            return .permissionDenied
        }
        throw Self.error(from: error)
    }

    private static func isMediaSharingAPIUnavailable(_ message: String) -> Bool {
        let normalized = message.lowercased()
        return normalized == "http 404"
            || normalized == "http 405"
            || normalized == "http 410"
            || normalized == "http 501"
            || normalized.contains("sharing is disabled")
            || normalized.contains("sharing disabled")
            || normalized.contains("share feature is disabled")
            || normalized.contains("not found")
            || normalized.contains("not implemented")
            || normalized.contains("unknown api")
            || normalized.contains("unknown method")
            || normalized.contains("unsupported method")
    }
}

private enum SubsonicCompatibilityError: Error {
    case tokenAuthenticationUnsupported
    case directCatalogUnavailable
    case catalogChangedDuringPagination
}

private struct SubsonicHTTPStatusError: Error {
    let statusCode: Int
    var failure: HTTPResponseFailure? = nil
}

// MARK: - Subsonic JSON models

/// 所有 `subsonic-response` 容器共有的应用层状态。`requestJSON` 据此统一校验:
/// status != "ok" 即应用层失败(含认证 error 40/41), 抛错而非当作空结果。
private protocol SubsonicResponseContainer: Decodable {
    var status: String { get }
    var error: SubsonicError? { get }
}

private struct Envelope<C: Decodable>: Decodable {
    let subsonicResponse: C
    enum CodingKeys: String, CodingKey { case subsonicResponse = "subsonic-response" }
}

private struct SubsonicError: Decodable {
    let code: Int
    let message: String?
}

/// 媒体接口(download / stream)回的失败包; 失败包里可能没有 error。
private struct SubsonicMediaFailure {
    let error: SubsonicError?
}

/// `download` 被服务器以「无权」拒绝(关了下载)。只在取整首原文件时出现, 由那里改走 stream。
private struct SubsonicDownloadRejection: Error {
    let reason: String
    let underlying: Error
}

/// `stream?format=raw` 给的不是原文件的编码。
private struct SubsonicTranscodedRawStream: Error {
    let reason: String
}

private final class SubsonicMediaErrorXMLParser: NSObject, XMLParserDelegate {
    private var depth = 0
    private(set) var status: String?
    private(set) var error: SubsonicError?

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        depth += 1
        if depth == 1 {
            guard elementName == "subsonic-response" else {
                parser.abortParsing()
                return
            }
            status = attributes["status"]
        } else if depth == 2, elementName == "error", let code = attributes["code"].flatMap(Int.init) {
            error = SubsonicError(code: code, message: attributes["message"])
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName: String?) {
        depth -= 1
    }
}

private struct PingContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let type: String?            // "navidrome" / "airsonic" / "gonic" / ...
    let openSubsonic: Bool?
}

private struct EmptyContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
}

private struct OpenSubsonicExtensionsContainer: SubsonicResponseContainer {
    struct Extension: Decodable {
        let name: String?
    }
    let status: String
    let error: SubsonicError?
    let openSubsonicExtensions: [Extension]?
}

private struct MediaSharesContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let shares: OpenSubsonicMediaShareList?
}

private struct ScanStatusContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let scanStatus: SubsonicScanStatus?
}

private struct SubsonicScanStatus: Decodable {
    let scanning: Bool
    let count: Int64?
    let lastScan: String?
    let error: String?
}

private struct GetSongContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let song: SubsonicChild?
}

private struct LegacyLyricsContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let lyrics: LegacyLyrics?
}

private struct LegacyLyrics: Decodable {
    let value: String?           // 歌词纯文本(Subsonic 把元素文本放在 "value")
}

private struct MusicFoldersContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let musicFolders: MusicFolders?
}

private struct MusicFolders: Decodable {
    let musicFolder: [MusicFolder]?
}

private struct MusicFolder: Decodable {
    let id: Int
    let name: String?
}

private struct AlbumListContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let albumList2: AlbumList2?
}

private struct AlbumList2: Decodable {
    let album: [AlbumSummary]?
}

private struct SubsonicReleaseTypes: Decodable, Sendable {
    let value: String?

    init(from decoder: Decoder) throws {
        // A malformed optional tag must not make the entire album page unreadable.
        let tags = try SubsonicLenientList<String>(from: decoder).elements.compactMap { tag in
            tag?.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        value = tags.isEmpty ? nil : tags.joined(separator: "; ")
    }
}

private struct AlbumSummary: Decodable, Sendable {
    var releaseTypes: SubsonicReleaseTypes?
    var version: OpenSubsonicAlbumVersion?
    let id: String
    let name: String?
    let artist: String?
    var artists: [SubsonicArtistID3]?
    let coverArt: String?
    let created: String?
}

/// 专辑评分只解这两个字段,不动整库走查用的 `AlbumSummary`:哪个服务器把评分写成了
/// 别的类型,也只影响评分读回,不会让扫描解码失败。
private struct RatedAlbumSummary: Decodable, Sendable {
    let id: String
    let userRating: Int?
}

private struct RatedAlbumList2: Decodable {
    let album: [RatedAlbumSummary]?
}

private struct RatedAlbumListContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let albumList2: RatedAlbumList2?
}

private struct RatedAlbumContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let album: RatedAlbumSummary?
}

private struct AlbumContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let album: AlbumWithSongs?
}

private struct Search3Container: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let searchResult3: SearchResult3?
}

private struct SearchResult3: Decodable {
    let album: [AlbumSummary]?
    let song: [SubsonicChild]?
}

private struct Search2Container: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let searchResult2: SearchResult3?
}

private struct ArtistInfoContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let artistInfo2: ArtistInfo?
}

private struct ArtistInfo: Decodable {
    let biography: String?
    let largeImageUrl: String?
    let mediumImageUrl: String?
    let smallImageUrl: String?
}

/// 能把服务器上存着的专辑 / 艺人简介读回来(只读)。Subsonic 一族与它们的双地址代理都有。
protocol ServerInsightReadingConnector: MusicSourceConnector {
    func serverInsightOverview(
        _ kind: LibraryInsightKind,
        subjectName: String,
        for song: Song
    ) async throws -> String?
}

extension SubsonicSource: ServerInsightReadingConnector {}

private struct AlbumInfoContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let albumInfo: AlbumInfo?
}

private struct AlbumInfo: Decodable {
    let notes: String?
}

private struct ArtistContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let artist: SubsonicArtistID3?
}

private struct AlbumWithSongs: Decodable, Sendable {
    let releaseTypes: SubsonicReleaseTypes?
    let version: OpenSubsonicAlbumVersion?
    let id: String?
    let songCount: Int?
    let song: [SubsonicChild]?
    let artistId: String?
    let artists: [SubsonicArtistID3]?
    let isCompilation: Bool?
}

private struct LegacyAlbumResult: Sendable {
    let index: Int
    let album: AlbumSummary
    let songs: [SubsonicChild]
}

/// Subsonic "Child" 元素(歌曲)。字段名遵循 Subsonic/OpenSubsonic 规范。
private struct SubsonicChild: Decodable, Sendable {
    let id: String
    let version: OpenSubsonicAlbumVersion?
    let isExternal: Bool?
    let title: String?
    let album: String?
    let artist: String?
    let displayArtist: String?
    let artists: [SubsonicArtistID3]?
    let displayAlbumArtist: String?
    let albumArtists: [SubsonicArtistID3]?
    let albumId: String?
    let artistId: String?
    let track: Int?
    let discNumber: Int?
    let year: Int?
    let genre: String?
    /// OpenSubsonic：`genre` 只有第一个，全部流派在这里。
    let genres: ServerGenreList?
    let coverArt: String?
    let size: Int64?
    let suffix: String?
    let duration: Int?
    let bitRate: Int?
    let path: String?
    let isVideo: Bool?
    let created: String?
    let playCount: Int?
    let played: String?
    let userRating: Int?
    // OpenSubsonic 扩展
    let samplingRate: Int?
    let bitDepth: Int?
    let channelCount: Int?
    let replayGain: SubsonicReplayGain?
}

/// OpenSubsonic `replayGain`。Navidrome 只给扫到的那几项，其余省略；
/// 写坏的值当作没有，不让整首歌解码失败。
private struct SubsonicReplayGain: Decodable, Sendable {
    let trackGain: Double?
    let trackPeak: Double?
    let albumGain: Double?
    let albumPeak: Double?

    private enum CodingKeys: String, CodingKey {
        case trackGain, trackPeak, albumGain, albumPeak
    }

    init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        func value(_ key: CodingKeys) -> Double? {
            guard let container else { return nil }
            let number: Double?
            if let double = try? container.decodeIfPresent(Double.self, forKey: key) {
                number = double
            } else if let text = try? container.decodeIfPresent(String.self, forKey: key) {
                number = Double(text.trimmingCharacters(in: .whitespaces))
            } else {
                number = nil
            }
            guard let number, number.isFinite else { return nil }
            return number
        }
        trackGain = value(.trackGain)
        trackPeak = value(.trackPeak)
        albumGain = value(.albumGain)
        albumPeak = value(.albumPeak)
    }
}

private struct SubsonicArtistID3: Decodable, Sendable {
    let id: String?
    let name: String?
    let coverArt: String?
    let artistImageURL: String?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case coverArt
        case artistImageURL = "artistImageUrl"
    }
}

private struct PlaylistsContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let playlists: PlaylistList?
}

private struct PlaylistList: Decodable {
    let playlist: SubsonicLenientList<PlaylistSummary>?
}

/// 歌单列表里的一条。只读镜像要用的几个字段, 每个都可以缺或写法不同;
/// id 字符串、整数都收, 读不出就是 nil 由调用方计数。
private struct PlaylistSummary: Decodable {
    let id: String?
    let name: String?
    let comment: String?
    let songCount: Int?
    let coverArt: String?
    let owner: String?
    let readonly: Bool?

    enum CodingKeys: String, CodingKey { case id, name, comment, songCount, coverArt, owner, readonly }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = SubsonicLenientValue.string(container, .id)
        name = SubsonicLenientValue.string(container, .name)
        comment = try? container.decode(String.self, forKey: .comment)
        songCount = SubsonicLenientValue.int(container, .songCount)
        coverArt = SubsonicLenientValue.string(container, .coverArt)
        owner = SubsonicLenientValue.string(container, .owner)
        readonly = SubsonicLenientValue.bool(container, .readonly)
    }
}

/// 曲目身份与展示资料分别容错，坏标签不会丢掉歌单成员。
private struct PlaylistEntryRef: Decodable {
    let id: String?
    let title: String?
    let artists: [String]
    let album: String?
    let duration: Double?

    enum CodingKeys: String, CodingKey { case id, title, artist, artists, album, duration }
    private struct Artist: Decodable { let name: String? }

    init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        id = container.flatMap { SubsonicLenientValue.string($0, .id) }
        title = container.flatMap { SubsonicLenientValue.string($0, .title) }
        album = container.flatMap { SubsonicLenientValue.string($0, .album) }
        let names = (try? container?.decode([Artist].self, forKey: .artists))?.compactMap(\.name) ?? []
        artists = names.isEmpty ? container.flatMap { SubsonicLenientValue.string($0, .artist) }.map { [$0] } ?? [] : names
        duration = (try? container?.decode(Double.self, forKey: .duration))
            ?? container.flatMap { SubsonicLenientValue.string($0, .duration) }.flatMap(Double.init)
    }

    var playlistTrack: ExternalPlaylistTrack? {
        id.map { ExternalPlaylistTrack(title: title ?? "", artists: artists, album: album,
                                      duration: duration, externalID: $0) }
    }
}

/// 有的实现把只有一项的数组写成单个对象。两种写法都收, 逐项读,
/// 读不出的那一项记为 nil, 不让整份响应解码失败。
private struct SubsonicLenientList<Element: Decodable>: Decodable {
    let elements: [Element?]

    private struct Lossy: Decodable {
        let value: Element?
        init(from decoder: Decoder) throws { value = try? Element(from: decoder) }
    }

    init(from decoder: Decoder) throws {
        if let array = try? decoder.singleValueContainer().decode([Lossy].self) {
            elements = array.map(\.value)
        } else {
            elements = [try? Element(from: decoder)]
        }
    }
}

private enum SubsonicLenientValue {
    static func string<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key) -> String? {
        if let text = try? container.decode(String.self, forKey: key) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = try? container.decode(Int64.self, forKey: key) { return String(number) }
        return nil
    }

    static func int<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key) -> Int? {
        if let number = try? container.decode(Int.self, forKey: key) { return number }
        return (try? container.decode(String.self, forKey: key)).flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    static func bool<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key) -> Bool? {
        if let flag = try? container.decode(Bool.self, forKey: key) { return flag }
        switch (try? container.decode(String.self, forKey: key))?.lowercased() {
        case "true", "1": return true
        case "false", "0": return false
        default: return nil
        }
    }
}

private struct PlaylistContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let playlist: PlaylistWithEntries?
}

private struct Starred2Container: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let starred2: Starred2?
}

/// 逐条读：一首收藏缺 id 或字段类型写怪了只丢它自己，读不出的条数留着供调用方判断清单是否完整。
private struct Starred2: Decodable {
    // crash-pattern: allow song-id-collection-property transient Decodable payload of user-starred track IDs from a single getStarred2 API response
    let songIDs: [String]
    let tracks: [ExternalPlaylistTrack]
    /// 完整读出的曲目也用于补入尚未扫描到的服务器收藏。
    let song: [SubsonicChild]
    let stamps: [SubsonicStarredStamp]
    let album: [AlbumSummary]
    let artist: [SubsonicArtistID3]
    let unreadableSongCount: Int
    let unreadableCollectionCount: Int

    enum CodingKeys: String, CodingKey { case song, album, artist }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let songRefs = (try? container.decodeIfPresent(SubsonicLenientList<PlaylistEntryRef>.self, forKey: .song))?.elements ?? []
        (songIDs, tracks) = (songRefs.compactMap { $0?.id }, songRefs.compactMap { $0?.playlistTrack })
        unreadableSongCount = songRefs.count - songIDs.count
        song = (try? container.decodeIfPresent(SubsonicLenientList<SubsonicChild>.self, forKey: .song))?.elements.compactMap { $0 } ?? []
        stamps = (try? container.decodeIfPresent(SubsonicLenientList<SubsonicStarredStamp>.self, forKey: .song))?.elements.compactMap { $0 } ?? []
        let albums = (try? container.decodeIfPresent(SubsonicLenientList<AlbumSummary>.self, forKey: .album))?.elements ?? []
        let artists = (try? container.decodeIfPresent(SubsonicLenientList<SubsonicArtistID3>.self, forKey: .artist))?.elements ?? []
        (album, artist) = (albums.compactMap { $0 }, artists.compactMap { $0 })
        unreadableCollectionCount = albums.count - album.count + artists.count - artist.count
    }
}

/// `playlistWithSongs`: 曲目字段是单数 `entry`, 装的是 Child 数组。
/// 镜像只读得到的几个字段, 写法不规整也照收。
private struct PlaylistWithEntries: Decodable {
    /// 只有 `createPlaylist` 的响应要靠它找回新歌单; `getPlaylist` 调用方本来就知道 id。
    let id: String?
    let name: String?
    let comment: String?
    let songCount: Int?
    let coverArt: String?
    let owner: String?
    let readonly: Bool?
    let entry: SubsonicLenientList<PlaylistEntryRef>?

    enum CodingKeys: String, CodingKey { case id, name, comment, songCount, coverArt, owner, readonly, entry }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = SubsonicLenientValue.string(container, .id)
        name = SubsonicLenientValue.string(container, .name)
        comment = try? container.decode(String.self, forKey: .comment)
        songCount = SubsonicLenientValue.int(container, .songCount)
        coverArt = SubsonicLenientValue.string(container, .coverArt)
        owner = SubsonicLenientValue.string(container, .owner)
        readonly = SubsonicLenientValue.bool(container, .readonly)
        entry = try? container.decodeIfPresent(SubsonicLenientList<PlaylistEntryRef>.self, forKey: .entry)
    }
}

private struct InternetRadioStationsContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let internetRadioStations: InternetRadioStationList?
}

private struct SimilarSongs2Container: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let similarSongs2: SimilarSongList?
}

private struct SimilarSongsContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let similarSongs: SimilarSongList?
}

private struct SimilarSongList: Decodable {
    let song: [SubsonicChild]?
}

private struct InternetRadioStationList: Decodable {
    let internetRadioStation: [SubsonicInternetRadioStation]?
}

private struct SubsonicInternetRadioStation: Decodable {
    let id: FlexibleID
    let name: String?
    let streamURL: String?
    let homePageURL: String?
    let coverArt: String?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case coverArt
        case streamURL = "streamUrl"
        case homePageURL = "homePageUrl"
    }
}

/// 歌单 ID 在规范里是字符串(Navidrome 给 UUID), 但部分实现按整数序列化 JSON
/// (musicFolder.id 就是这种情况, 见 `MusicFolder`)。歌单 ID 只用于回传
/// `getPlaylist?id=` 和派生本地镜像 ID, 两种形状都按原文收下即可。
private struct FlexibleID: Decodable {
    let value: String

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let string = try? container.decode(String.self) {
            value = string
        } else if let int = try? container.decode(Int.self) {
            value = String(int)
        } else {
            throw DecodingError.typeMismatch(
                String.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Playlist id is neither a string nor an integer"
                )
            )
        }
    }
}

private struct LyricsContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let lyricsList: LyricsList?
}

private struct LyricsList: Decodable {
    let structuredLyrics: [OpenSubsonicLyricsConverter.Track]?
}

/// Airsonic's editor uses a separate web session from its REST API. Keep
/// cookies source-local and capture login redirects before following them.
private actor AirsonicTagEditorClient {
    private let baseURL: URL
    private let username: String
    private let password: String
    private let session: URLSession
    private var cookies: [String: String] = [:]

    init(baseURL: URL, username: String, password: String, session: URLSession?, tlsHostname: String?) {
        self.baseURL = baseURL
        self.username = username
        self.password = password
        let configuration = session?.configuration ?? .ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        self.session = URLSession(configuration: configuration, delegate: AirsonicWebSessionDelegate(
            trust: SmartSSLDelegate(redirectPolicy: .sameEndpoint,
                alternateServerTrustHostname: tlsHostname,
                alternateServerTrustEndpoint: NetworkEndpointIdentity(url: baseURL))
        ), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func edit(mediaFileID: Int, values: AirsonicTagValues, nativeSubsonic: Bool = false) async throws {
        cookies.removeAll()
        let loginRoute = nativeSubsonic ? "login.view" : "login"
        let login = try await request(loginRoute)
        var fields = ["j_username": username, "j_password": password]
        let submitRoute: String
        if nativeSubsonic {
            guard let route = AirsonicTagEditingProtocol.subsonicLoginRoute(in: login, baseURL: baseURL) else {
                throw SourceError.connectionFailed(String(localized: "metadata_writeback_error_unsupported"))
            }
            submitRoute = route
            if let csrf = AirsonicTagEditingProtocol.csrf(in: login) { fields[csrf.parameter] = csrf.token }
        } else {
            guard let csrf = AirsonicTagEditingProtocol.csrf(in: login) else { throw SourceError.authenticationFailed }
            fields[csrf.parameter] = csrf.token
            submitRoute = loginRoute
        }
        _ = try await request(submitRoute, body: AirsonicTagEditingProtocol.form(fields), contentType: "application/x-www-form-urlencoded")
        let editorRoute = nativeSubsonic ? "editTags.view" : "editTags"
        let page = try await request(editorRoute, query: [URLQueryItem(name: "id", value: String(mediaFileID))])
        if page.contains("tagService.setTags") {
            try await editDWR(mediaFileID: mediaFileID, values: values, editorRoute: editorRoute)
        } else if page.contains("/app/tags/edit") {
            let index = try await request("index")
            guard let csrf = AirsonicTagEditingProtocol.csrf(in: index) else { throw SourceError.authenticationFailed }
            try await editAdvanced(mediaFileID: mediaFileID, values: values, csrfHeader: csrf.header, csrfToken: csrf.token)
        } else {
            throw SourceError.connectionFailed(String(localized: "metadata_writeback_error_unsupported"))
        }
    }

    private func request(
        _ route: String, query: [URLQueryItem] = [], body: Data? = nil,
        contentType: String? = nil
    ) async throws -> String {
        let url = ProxyPrefixedBasePathPolicy.appending(route, to: baseURL)
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw URLError(.badURL) }
        if !query.isEmpty { components.queryItems = query }
        guard let target = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: target)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(baseURL.absoluteString, forHTTPHeaderField: "Referer")
        request.timeoutInterval = 30
        for _ in 0..<6 {
            try Task.checkCancellation()
            let root = baseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let currentURL = request.url,
                  HTTPRedirectSecurityPolicy.allows(from: baseURL, to: currentURL),
                  root.isEmpty || currentURL.path == "/" + root || currentURL.path.hasPrefix("/" + root + "/") else {
                throw SourceError.authenticationFailed
            }
            request.httpShouldHandleCookies = false
            request.setValue(cookies.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
            let (data, response) = try await TrustedHTTPTransport.dataWithoutRedirects(
                for: request, session: session, maxBytes: 2 * 1_024 * 1_024
            )
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            let headers = Dictionary(http.allHeaderFields.compactMap { key, value -> (String, String)? in
                guard let key = key as? String, let value = value as? String else { return nil }
                return (key, value)
            }, uniquingKeysWith: { _, last in last })
            for cookie in HTTPCookie.cookies(withResponseHeaderFields: headers, for: currentURL) {
                cookies[cookie.name] = cookie.value
            }
            if let next = HTTPRedirectRequestPolicy.redirectedRequest(from: request, response: http) {
                request = next
                continue
            }
            guard (200...299).contains(http.statusCode) else {
                if http.statusCode == 401 { throw SourceError.authenticationFailed }
                if http.statusCode == 403 { throw SourceError.connectionFailed(String(localized: "auth_permission_denied")) }
                throw SourceError.connectionFailed("HTTP \(http.statusCode)")
            }
            return String(decoding: data, as: UTF8.self)
        }
        throw URLError(.httpTooManyRedirects)
    }

    private func editAdvanced(mediaFileID: Int, values: AirsonicTagValues, csrfHeader: String, csrfToken: String) async throws {
        let route = "websocket/000/\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
        let opened = try await request(route + "/xhr", body: Data())
        guard opened.trimmingCharacters(in: .whitespacesAndNewlines) == "o" else { throw URLError(.cannotParseResponse) }
        let connect = AirsonicTagEditingProtocol.stomp("CONNECT", headers: [
            "accept-version": "1.2,1.1", "heart-beat": "0,0", csrfHeader: csrfToken,
        ])
        _ = try await request(route + "/xhr_send", body: AirsonicTagEditingProtocol.sockJSBody([connect]), contentType: "application/json; charset=UTF-8")
        _ = try await poll(route: route, command: "CONNECTED")
        let subscribe = AirsonicTagEditingProtocol.stomp("SUBSCRIBE", headers: [
            "id": "primuse-tags", "destination": "/user/queue/tags/edit", "ack": "auto",
        ])
        let payload = try values.advancedPayload(mediaFileID: mediaFileID)
        let edit = AirsonicTagEditingProtocol.stomp("SEND", headers: [
            "destination": "/app/tags/edit", "content-type": "application/json",
            "content-length": String(payload.utf8.count),
        ], body: payload)
        _ = try await request(route + "/xhr_send", body: AirsonicTagEditingProtocol.sockJSBody([subscribe, edit]), contentType: "application/json; charset=UTF-8")
        let result = try await poll(route: route, command: "MESSAGE")
        let disconnect = AirsonicTagEditingProtocol.stomp("DISCONNECT", headers: [:])
        _ = try? await request(route + "/xhr_send", body: AirsonicTagEditingProtocol.sockJSBody([disconnect]), contentType: "application/json; charset=UTF-8")
        guard result == "UPDATED" || result == "SKIPPED" else {
            throw SourceError.connectionFailed(result.isEmpty ? String(localized: "metadata_writeback_error_invalid_state") : result)
        }
    }

    private func editDWR(mediaFileID: Int, values: AirsonicTagValues, editorRoute: String) async throws {
        let page = ProxyPrefixedBasePathPolicy.appending(editorRoute, to: baseURL).path + "?id=\(mediaFileID)"
        let handshake = try await request("dwr/call/plaincall/__System.pageLoaded.dwr", body:
            AirsonicTagEditingProtocol.dwrBody(batch: 0, page: page, httpSessionID: cookies["JSESSIONID"] ?? "", scriptSessionID: nil),
            contentType: "text/plain; charset=UTF-8")
        let scriptSession = try AirsonicTagEditingProtocol.dwrScriptSession(handshake)
        let response = try await request("dwr/call/plaincall/tagService.setTags.dwr", body:
            AirsonicTagEditingProtocol.dwrBody(batch: 1, page: page, httpSessionID: cookies["JSESSIONID"] ?? "", scriptSessionID: scriptSession,
                mediaFileID: mediaFileID, values: values), contentType: "text/plain; charset=UTF-8")
        let result = try AirsonicTagEditingProtocol.dwrResult(response, batch: 1)
        guard result == "UPDATED" || result == "SKIPPED" else {
            throw SourceError.connectionFailed(result.isEmpty ? String(localized: "metadata_writeback_error_invalid_state") : result)
        }
    }

    private func poll(route: String, command: String) async throws -> String {
        var buffered = ""
        for _ in 0..<3 {
            let response = try await request(route + "/xhr", body: Data())
            for chunk in try AirsonicTagEditingProtocol.sockJSMessages(response) {
                buffered += chunk
                guard buffered.utf8.count <= 1_024 * 1_024 else { throw URLError(.dataLengthExceedsMaximum) }
                while let end = buffered.firstIndex(of: "\0") {
                    let frame = String(buffered[...end])
                    buffered.removeSubrange(...end)
                    let parsed = try AirsonicTagEditingProtocol.stompResponse(frame)
                    if parsed.command == "ERROR" { throw SourceError.connectionFailed(String(localized: "metadata_writeback_error_invalid_state")) }
                    if parsed.command == command,
                       command != "MESSAGE" || parsed.headers["subscription"] == "primuse-tags" {
                        return parsed.body
                    }
                }
            }
        }
        throw URLError(.timedOut)
    }
}

private final class AirsonicWebSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    let trust: SmartSSLDelegate
    init(trust: SmartSSLDelegate) { self.trust = trust }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await trust.urlSession(session, didReceive: challenge)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await trust.urlSession(session, task: task, didReceive: challenge)
    }
}

extension SubsonicSource {
    func writeScrapedMetadata(
        original: Song, updated: Song, coverData: Data?,
        lyricsLines: [LyricLine]?, lyricsContent: String?
    ) async -> MediaServerWritebackResult {
        let changed = TagMetadataWritebackField.changedFields(from: original, to: updated, includesCover: coverData?.isEmpty == false)
        let supported: Set<TagMetadataWritebackField> = [.title, .artist, .album, .genre, .year, .trackNumber]
        let writable = sourceType == .airsonic || sourceType == .subsonic ? changed.intersection(supported) : []
        let unavailable = String(localized: "metadata_writeback_error_unsupported")
        var result = MediaServerWritebackResult()
        result.fieldResults = changed.subtracting(writable).map {
            TagMetadataFieldWritebackResult(field: $0, disposition: .unsupported(unavailable))
        }
        if !changed.subtracting(writable).isEmpty || lyricsContent != nil || lyricsLines != nil {
            result.unsupported.append(unavailable)
        }
        guard !writable.isEmpty else { return result }
        do {
            try await connect()
            let implementation = serverType?.lowercased()
            guard sourceType == .airsonic || implementation == nil || implementation == "subsonic"
                || implementation?.hasPrefix("airsonic") == true else {
                result.unsupported.append(unavailable)
                result.fieldResults += writable.map { .init(field: $0, disposition: .unsupported(unavailable)) }
                return result
            }
            let user: TagEditorUserContainer = try await requestJSON("getUser", query: [URLQueryItem(name: "username", value: username)])
            guard user.user?.coverArtRole == true else { throw SourceError.connectionFailed(String(localized: "auth_permission_denied")) }
            guard original.sourceID == sourceID, original.sourceID == updated.sourceID, original.filePath == updated.filePath,
                  let id = songID(from: original.filePath), let numericID = Int(id), numericID > 0 else {
                throw SourceError.fileNotFound(original.filePath)
            }
            let before: GetSongContainer = try await requestJSON("getSong", query: [URLQueryItem(name: "id", value: id)])
            guard let current = before.song, current.id == id else { throw SourceError.fileNotFound(original.filePath) }
            // Both native protocols replace all six fields. Preserve fresh
            // server values for fields the user did not edit.
            var values = AirsonicTagValues(title: current.title ?? "", artist: current.artist ?? "",
                album: current.album ?? "", genre: current.genre ?? "", year: current.year, track: current.track)
            if writable.contains(.title) { values.title = updated.title }
            if writable.contains(.artist) { values.artist = updated.artistName ?? "" }
            if writable.contains(.album) { values.album = updated.albumTitle ?? "" }
            if writable.contains(.genre) { values.genre = updated.genre ?? "" }
            if writable.contains(.year) { values.year = updated.year }
            if writable.contains(.trackNumber) { values.track = updated.trackNumber }
            let editor = AirsonicTagEditorClient(baseURL: baseURL, username: username, password: webPassword,
                session: session, tlsHostname: alternateTLSValidationHostname)
            let ext = (original.filePath as NSString).pathExtension
            let cache = cacheDirectory.appendingPathComponent("\(id).\(ext.isEmpty ? "bin" : ext)")
            // A lost response can follow a successful audio-file mutation.
            defer { try? FileManager.default.removeItem(at: cache) }
            try await editor.edit(mediaFileID: numericID, values: values,
                                  nativeSubsonic: sourceType == .subsonic && implementation?.hasPrefix("airsonic") != true)
            let after: GetSongContainer = try await requestJSON("getSong", query: [URLQueryItem(name: "id", value: id)])
            guard let readback = after.song, readback.id == id else { throw URLError(.cannotParseResponse) }
            for field in writable {
                let matches: Bool
                switch field {
                case .title: matches = (readback.title ?? "") == values.title
                case .artist: matches = (readback.artist ?? "") == values.artist
                case .album: matches = (readback.album ?? "") == values.album
                case .genre: matches = (readback.genre ?? "") == values.genre
                case .year: matches = readback.year == values.year
                case .trackNumber: matches = readback.track == values.track
                case .albumArtist, .discNumber, .cover: matches = false
                }
                let detail = String(localized: "metadata_writeback_media_readback_mismatch")
                result.fieldResults.append(TagMetadataFieldWritebackResult(field: field, disposition: matches ? .written : .failed(detail)))
                if matches { result.metadataWritten = true }
                else if !result.errors.contains(detail) { result.errors.append(detail) }
            }
        } catch {
            result.errors.append(error.localizedDescription)
            result.fieldResults.append(contentsOf: writable.map { TagMetadataFieldWritebackResult(field: $0, disposition: .failed(error.localizedDescription)) })
        }
        return result
    }

    func removeLyrics(for song: Song) async -> MediaServerWritebackResult {
        MediaServerWritebackResult(unsupported: [String(localized: "metadata_writeback_error_unsupported")])
    }
}

private struct TagEditorUserContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let user: TagEditorUser?
}

private struct TagEditorUser: Decodable {
    let coverArtRole: Bool?
    let adminRole: Bool?
}

extension SubsonicSource: CatalogDriftReportingConnector {
    func takeCatalogDriftObservation() -> Bool {
        defer { catalogDriftInLastWalk = false }
        return catalogDriftInLastWalk
    }
}

extension SubsonicSource: ServerRatingObservingConnector {
    func takeObservedServerRatings() -> [String: Int] {
        defer { observedServerRatings.removeAll(keepingCapacity: false) }
        return observedServerRatings
    }

    func takeObservedSongAlbumIDs() -> [String: String] {
        defer {
            observedSongAlbumIDs.removeAll(keepingCapacity: false)
            observedAlbumIDPool.removeAll(keepingCapacity: false)
        }
        return observedSongAlbumIDs
    }
}

extension SubsonicSource: ServerAlbumRatingConnector {}

// MARK: - Navidrome 管理员(#148)

extension SubsonicSource: ServerAdminConnector {
    private func mapNavidromeFailure<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let failure as NavidromeAdmin.Failure {
            switch failure {
            case .unavailable: throw ServerAdmin.Failure.unavailable
            case .notAdmin: throw ServerAdmin.Failure.notAdmin
            case .authenticationFailed: throw ServerAdmin.Failure.authenticationFailed
            case .accountMismatch: throw ServerAdmin.Failure.accountMismatch
            case .invalidResponse: throw ServerAdmin.Failure.invalidResponse
            case .rejected(_, let message):
                if message?.contains("unique") == true { throw ServerAdmin.Failure.duplicateName }
                throw ServerAdmin.Failure.rejected(message)
            }
        }
    }

    func serverAdminAccess() async throws -> ServerAdmin.Access? {
        do {
            return try await mapNavidromeFailure {
                try await withNavidromeAdmin { session, _, _ in
                    ServerAdmin.Access(
                        userID: session.userID, username: session.username, isAdmin: session.isAdmin,
                        editsDisplayName: true, editsEmail: true
                    )
                }
            }
        } catch ServerAdmin.Failure.unavailable {
            return nil
        }
    }

    func serverAdminUsers() async throws -> [ServerAdmin.User] {
        try await mapNavidromeFailure {
            try await withNavidromeAdmin { session, url, load in
                try await NavidromeAdmin.users(baseURL: url, session: &session, load: load).map { user in
                    ServerAdmin.User(
                        id: user.id, userName: user.userName,
                        displayName: user.name, email: user.email,
                        isAdmin: user.isAdmin,
                        lastSeenAt: user.lastAccessAt ?? user.lastLoginAt,
                        libraryIDs: user.libraries.map { $0.map { String($0.id) } }
                    )
                }
            }
        }
    }

    func serverAdminLibraries() async throws -> [ServerAdmin.Library]? {
        try await mapNavidromeFailure {
            try await withNavidromeAdmin { session, url, load in
                try await NavidromeAdmin.libraries(baseURL: url, session: &session, load: load)?.map {
                    ServerAdmin.Library(id: String($0.id), name: $0.name, songCount: $0.totalSongs)
                }
            }
        }
    }

    func createServerAdminUser(_ draft: ServerAdmin.Draft) async throws {
        try await mapNavidromeFailure {
            try await withNavidromeAdmin { session, url, load in
                let created = try await NavidromeAdmin.createUser(
                    NavidromeAdmin.NewUser(
                        userName: draft.userName,
                        name: draft.displayName.isEmpty ? draft.userName : draft.displayName,
                        email: draft.email, password: draft.password ?? "", isAdmin: draft.isAdmin
                    ),
                    baseURL: url, session: &session, load: load
                )
                // 管理员能看全部媒体库,不用分配。
                if let ids = draft.libraryIDs?.compactMap(Int.init), !draft.isAdmin {
                    try await NavidromeAdmin.setLibraries(ids, forUser: created.id, baseURL: url, session: &session, load: load)
                }
            }
        }
    }

    func updateServerAdminUser(id: String, _ draft: ServerAdmin.Draft) async throws {
        try await mapNavidromeFailure {
            try await withNavidromeAdmin { session, url, load in
                let user = NavidromeAdmin.User(
                    id: id, userName: draft.userName,
                    name: draft.displayName.isEmpty ? draft.userName : draft.displayName,
                    email: draft.email, isAdmin: draft.isAdmin
                )
                try await NavidromeAdmin.updateUser(user, newPassword: draft.password, baseURL: url, session: &session, load: load)
                if let ids = draft.libraryIDs?.compactMap(Int.init), !draft.isAdmin {
                    try await NavidromeAdmin.setLibraries(ids, forUser: id, baseURL: url, session: &session, load: load)
                }
            }
        }
    }

    func deleteServerAdminUser(id: String) async throws {
        try await mapNavidromeFailure {
            try await withNavidromeAdmin { session, url, load in
                try await NavidromeAdmin.deleteUser(id: id, baseURL: url, session: &session, load: load)
            }
        }
    }
}

extension SubsonicSource: ServerSongSearchingConnector {
    func searchServerSongs(query: String, limit: Int) async throws -> [Song] {
        guard let trimmed = ServerSearchAvailabilityPolicy.normalizedQuery(query) else { return [] }
        let capped = max(1, min(limit, SubsonicCatalogPagingPolicy.pageSize))
        try await connect()
        try? await prepareLibraryScope(refreshing: false)

        let folderIDs: [String?]
        if let included = libraryScope?.includedLibraryIDs {
            if included.isEmpty { return [] }
            folderIDs = included.map(Optional.some)
        } else { folderIDs = [nil] }

        var songs: [Song] = []
        var seenIDs = Set<String>()
        for folderID in folderIDs {
            try Task.checkCancellation()
            let remaining = capped - songs.count
            guard remaining > 0 else { break }
            let children = try await requestSearchSongs(query: trimmed, limit: remaining, musicFolderID: folderID)
            for child in children {
                guard seenIDs.insert(child.id).inserted else { continue }
                songs.append(buildSong(from: child))
                if songs.count >= capped { break }
            }
        }
        return songs
    }

    private func requestSearchSongs(query: String, limit: Int, musicFolderID: String?) async throws -> [SubsonicChild] {
        var items = [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "artistCount", value: "0"),
            URLQueryItem(name: "albumCount", value: "0"),
            URLQueryItem(name: "songCount", value: String(limit)),
            URLQueryItem(name: "songOffset", value: "0"),
        ]
        if let musicFolderID { items.append(URLQueryItem(name: "musicFolderId", value: musicFolderID)) }
        do {
            let container: Search3Container = try await requestJSON("search3", query: items)
            if let songs = container.searchResult3?.song { return songs }
            if container.searchResult3 != nil { return [] }
        } catch is CancellationError { throw CancellationError() }
        catch SourceError.authenticationFailed { throw SourceError.authenticationFailed }
        catch {}
        let fallback: Search2Container = try await requestJSON("search2", query: items)
        return fallback.searchResult2?.song ?? []
    }
}

extension SubsonicSource: ServerSongPathProvidingConnector {
    func fetchServerFilePath(for path: String) async throws -> String? {
        guard let id = songID(from: path) else { return nil }
        try await connect()
        let response: GetSongContainer = try await requestJSON("getSong", query: [URLQueryItem(name: "id", value: id)])
        return SongPathPresentationPolicy.providerPath(response.song?.path)
    }
}

extension SubsonicSource {
    func fetchNowPlaying() async throws -> [ServerNowPlayingEntry] {
        try await connect()
        guard let url = buildRESTURL(method: "getNowPlaying", query: []) else {
            throw SourceError.connectionFailed("Invalid URL for getNowPlaying")
        }
        let executor = ServerRequestScheduler.shared.executor(baseURL: baseURL, account: "subsonic:" + username)
        let (data, response) = try await executor.execute(replay: .idempotent) { [session] in
            try await TrustedHTTPTransport.data(from: url, session: session)
        }
        try validate(response)
        return try ServerNowPlayingParser.parse(data: data)
    }
}
