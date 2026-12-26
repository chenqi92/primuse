import CryptoKit
import Foundation

public enum DaoLiYuServiceError: Error, LocalizedError, Sendable, Equatable {
    case missingCredential
    case invalidURL
    case authenticationFailed
    case badServerResponse(Int)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .missingCredential:
            return PMString("error.daoliyu.missingCredential")
        case .invalidURL:
            return PMString("error.daoliyu.invalidURL")
        case .authenticationFailed:
            return PMString("error.daoliyu.authenticationFailed")
        case .badServerResponse(let status):
            return PMString("error.daoliyu.http", String(status))
        case .invalidResponse(let detail):
            return PMString("error.daoliyu.invalidResponse", detail)
        }
    }
}

public struct DaoLiYuCatalogPage: Sendable {
    public let tracks: [DaoLiYuCatalogTrack]
    public let total: Int
    public let skip: Int
    public let take: Int
    public let rawCount: Int

    public init(tracks: [DaoLiYuCatalogTrack], total: Int, skip: Int, take: Int, rawCount: Int) {
        self.tracks = tracks
        self.total = total
        self.skip = skip
        self.take = take
        self.rawCount = rawCount
    }
}

public struct DaoLiYuCatalogTrack: Sendable {
    var playlistTrack: ExternalPlaylistTrack {
        ExternalPlaylistTrack(title: hasUsableCatalogTitle ? title : "", artists: artistName.map { [$0] } ?? [],
                              album: albumTitle, duration: durationSeconds, externalID: id)
    }
    public let id: String
    public let title: String
    public let hasUsableCatalogTitle: Bool
    public let albumID: String?
    public let albumTitle: String?
    public let artistID: String?
    public let artistName: String?
    public let albumArtist: String?
    public let trackNumber: Int?
    public let discNumber: Int?
    public let durationSeconds: Double
    public let fileExtension: String?
    public let serverFilePath: String?
    public let fileSize: Int64
    public let bitRate: Int?
    public let sampleRate: Int?
    public let bitDepth: Int?
    public let genre: String?
    public let year: Int?
    public let createdAt: Date?
    public let updatedAt: Date?
    public let coverReference: String?
    public let synchronizedLyrics: String?
    public let plainLyrics: String?

    public init?(json: [String: Any]) {
        guard let id = daoLiYuNonemptyString(json["id"]) else { return nil }
        self.id = id
        let catalogTitle = daoLiYuNonemptyString(json["title"])
        self.title = catalogTitle ?? "Unknown"
        self.hasUsableCatalogTitle = ServerCatalogMetadataInspectionPolicy.hasUsableTitle(
            catalogTitle
        )

        let album = json["album"] as? [String: Any]
        let artist = json["artist"] as? [String: Any]
        let artists = json["artists"] as? [[String: Any]] ?? []
        self.albumID = daoLiYuNonemptyString(json["albumId"])
            ?? daoLiYuNonemptyString(album?["id"])
        self.albumTitle = daoLiYuNonemptyString(json["albumTitle"])
            ?? daoLiYuNonemptyString(album?["title"])
        self.artistID = daoLiYuNonemptyString(json["artistId"])
            ?? daoLiYuNonemptyString(artist?["id"])
            ?? artists.compactMap { daoLiYuNonemptyString($0["id"]) }.first
        let explicitArtist = daoLiYuNonemptyString(json["artistName"])
            ?? daoLiYuNonemptyString(json["artistLabel"])
            ?? daoLiYuNonemptyString(artist?["name"])
        let artistNames = artists.compactMap { daoLiYuNonemptyString($0["name"]) }
        self.artistName = explicitArtist ?? (artistNames.isEmpty ? nil : artistNames.joined(separator: ", "))
        self.albumArtist = daoLiYuNonemptyString(json["albumArtist"])
            ?? daoLiYuNonemptyString(album?["albumArtist"])

        self.trackNumber = daoLiYuInt(json["trackNumber"]) ?? daoLiYuInt(json["track"])
        self.discNumber = daoLiYuInt(json["discNumber"]) ?? daoLiYuInt(json["disc"])
        self.durationSeconds = daoLiYuDouble(json["durationSeconds"])
            ?? daoLiYuDouble(json["duration"])
            ?? 0

        let rawFilePath = daoLiYuNonemptyString(json["filePath"])
        self.serverFilePath = rawFilePath
        let pathExtension = rawFilePath.map { ($0 as NSString).pathExtension }
        self.fileExtension = [
            daoLiYuNonemptyString(json["fileFormat"]),
            daoLiYuNonemptyString(json["detectedContainer"]),
            pathExtension,
        ]
        .compactMap { $0?.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() }
        .first(where: { !$0.isEmpty })
        self.fileSize = daoLiYuInt64(json["fileSize"]) ?? 0
        self.bitRate = daoLiYuInt(json["bitrate"])
        self.sampleRate = daoLiYuInt(json["sampleRate"])
        self.bitDepth = daoLiYuInt(json["bitDepth"])
        self.year = daoLiYuInt(json["year"])

        let genres = json["genres"] as? [Any] ?? []
        let genreNames = genres.compactMap { value -> String? in
            if let string = value as? String { return daoLiYuNonemptyString(string) }
            return daoLiYuNonemptyString((value as? [String: Any])?["name"])
        }
        self.genre = ServerGenreList(names: genreNames).genre(fallback: daoLiYuNonemptyString(json["genre"]))
        self.createdAt = Self.parseDate(json["createdAt"])
        self.updatedAt = Self.parseDate(json["updatedAt"])

        self.coverReference = [
            daoLiYuNonemptyString(json["coverArtUrl"]),
            daoLiYuNonemptyString(json["coverArtPath"]),
            daoLiYuNonemptyString(album?["coverArtUrl"]),
            daoLiYuNonemptyString(album?["coverArtPath"]),
        ].compactMap { $0 }.first
        self.synchronizedLyrics = Self.lyricsText(json["lyricsSync"])
        self.plainLyrics = Self.lyricsText(json["lyrics"])
    }

    public func makeSong(sourceID: String, serverBaseURL: URL) -> Song? {
        let suffix = fileExtension ?? ""
        guard let format = AudioFormat.from(fileExtension: suffix) else { return nil }
        let path = DaoLiYuAPIProtocol.trackPath(id: id, fileExtension: suffix)
        let revisionDate = updatedAt ?? createdAt
        let addedDate = createdAt.map(ServerSongCatalogMergePolicy.normalizedAddedDate)
        let coverURL = DaoLiYuAPIProtocol.coverURL(
            serverBaseURL: serverBaseURL,
            reference: coverReference
        )
        return Song(
            id: Self.hash("\(sourceID):daoliyu:\(id)"),
            title: title,
            albumID: albumID,
            artistID: artistID,
            albumTitle: albumTitle,
            artistName: artistName ?? albumArtist,
            albumArtistName: AlbumGroupingPolicy.resolvedAlbumArtistName(
                albumArtistName: albumArtist,
                trackArtistName: artistName
            ),
            trackNumber: trackNumber,
            discNumber: discNumber,
            duration: durationSeconds,
            fileFormat: format,
            filePath: path,
            sourceID: sourceID,
            fileSize: fileSize,
            bitRate: bitRate,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            genre: genre,
            year: year,
            lastModified: revisionDate,
            dateAdded: addedDate ?? Date(),
            coverArtFileName: coverURL?.absoluteString,
            revision: "daoliyu:\(Self.revisionValue(revisionDate)):\(fileSize)",
            serverDateAdded: addedDate,
            serverCatalogAlbum: (albumTitle == nil ? nil : albumID).map {
                ServerCatalogAlbumReference(id: $0, taggedArtist: albumArtist)
            },
            serverFilePath: serverFilePath
        )
    }

    private static func lyricsText(_ value: Any?) -> String? {
        if let text = daoLiYuNonemptyString(value) { return text }
        guard let dictionary = value as? [String: Any] else { return nil }
        return daoLiYuNonemptyString(dictionary["content"])
            ?? daoLiYuNonemptyString(dictionary["text"])
            ?? daoLiYuNonemptyString(dictionary["lrc"])
    }

    private static func parseDate(_ value: Any?) -> Date? {
        if let seconds = daoLiYuDouble(value), seconds > 0 {
            return Date(timeIntervalSince1970: seconds > 10_000_000_000 ? seconds / 1_000 : seconds)
        }
        guard let string = daoLiYuNonemptyString(value) else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: string) ?? ISO8601DateFormatter().date(from: string)
    }

    private static func revisionValue(_ date: Date?) -> Int64 {
        guard let date else { return 0 }
        return Int64(date.timeIntervalSince1970 * 1_000)
    }

    private static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// 歌单列表里的一条:只读镜像要用的 id 与名字。
public struct DaoLiYuPlaylistSummary: Sendable, Equatable {
    public let id: String
    public let name: String
}

/// 道理鱼的一个歌单与它的曲目 id(服务端顺序)。
public struct DaoLiYuPlaylist: Sendable, Equatable {
    public let id: String
    public let name: String
    public let trackIDs: [String]
    public var tracks: [ExternalPlaylistTrack] = []
}

public struct DaoLiYuPlaylistSnapshot: Sendable, Equatable {
    public let playlists: [DaoLiYuPlaylist]
    /// 出现在歌单列表里、但这次没能读到曲目的歌单。调用方要保留它们已有的镜像,
    /// 不能当成服务端已删除。
    public let failedPlaylistIDs: Set<String>
    /// 歌单列表里有读不出的条目时为 false:不在快照里的镜像也可能只是没读出来。
    public let isIndexComplete: Bool
}

/// Injectable request transport so application targets can apply their own
/// certificate and explicitly-approved cleartext policies without duplicating
/// the DaoLiYu protocol implementation.
public struct DaoLiYuRequestTransport: Sendable {
    public typealias DataLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    public typealias DownloadLoader = @Sendable (URLRequest) async throws -> (URL, URLResponse)

    private let dataLoader: DataLoader
    private let mediaDataLoader: DataLoader
    private let downloadLoader: DownloadLoader

    public init(
        data: @escaping DataLoader,
        mediaData: DataLoader? = nil,
        download: @escaping DownloadLoader
    ) {
        self.dataLoader = data
        self.mediaDataLoader = mediaData ?? data
        self.downloadLoader = download
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await dataLoader(request)
    }

    func mediaData(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await mediaDataLoader(request)
    }

    func download(for request: URLRequest) async throws -> (URL, URLResponse) {
        try await downloadLoader(request)
    }

    /// 接口走 `session`;取音频走 `mediaSession`,由 `HTTPMediaRedirectFollower` 逐跳跟到网盘。
    static func urlSession(_ session: URLSession, mediaSession: URLSession) -> Self {
        Self(
            data: {
                try await StreamResolverHTTPTransport.data(
                    for: $0,
                    session: session
                )
            },
            mediaData: { request in
                try await HTTPMediaRedirectFollower.response(for: request) {
                    try await StreamResolverHTTPTransport.data(for: $0, session: mediaSession)
                }
            },
            download: { request in
                try await HTTPMediaRedirectFollower.response(
                    for: request,
                    discard: { try? FileManager.default.removeItem(at: $0) }
                ) {
                    try await StreamResolverHTTPTransport.download(for: $0, session: mediaSession)
                }
            }
        )
    }
}

/// 道理鱼曲库、歌词和媒体流共用的原生 API 客户端。
public actor DaoLiYuServiceClient {
    /// 每个请求都写明同一个 User-Agent。公网 HTTP 走自己的明文通道,不会带系统那个;115 这类
    /// 网盘按要直链时的 User-Agent 签发链接,转过去那一跳换了标识就会被拒。
    private static let userAgent = "Primuse/1.0"
    private let sourceID: String
    public let baseURL: URL?
    private let username: String
    private let password: String?
    private let transport: DaoLiYuRequestTransport
    private let ownedSessions: [URLSession]
    private let sessionPersistence: SourceLoginSessionStore.Persistence
    private var didAttemptPersistenceLoad = false
    private var suppressPersistenceSync = false
    private var token: String? {
        didSet {
            guard !suppressPersistenceSync, let account = persistenceAccount else { return }
            if let token, !token.isEmpty {
                sessionPersistence.writeRecord(.init(token: token), for: account)
            } else if oldValue != nil {
                sessionPersistence.clearRecord(for: account)
            }
        }
    }

    private var persistenceAccount: SourceLoginSessionStore.Account? {
        guard let password, !password.isEmpty else { return nil }
        return SourceLoginSessionStore.Account(
            sourceID: sourceID, username: username, secret: password,
            qualifiers: ["daoliyu", baseURL?.absoluteString ?? ""]
        )
    }

    public init(
        source: MusicSource,
        credential: SourceCredential?,
        transport: DaoLiYuRequestTransport? = nil,
        sessionPersistence: SourceLoginSessionStore.Persistence? = nil
    ) {
        let credential = credential ?? SourceCredential()
        self.init(
            sourceID: source.id, host: source.host ?? "", port: source.port,
            useSSL: source.useSsl, basePath: source.basePath,
            username: credential.username ?? source.username ?? "",
            password: credential.password ?? "", transport: transport,
            sessionPersistence: sessionPersistence
        )
    }

    public init(
        sourceID: String,
        host: String,
        port: Int?,
        useSSL: Bool,
        basePath: String?,
        username: String,
        password: String,
        transport: DaoLiYuRequestTransport? = nil,
        sessionPersistence: SourceLoginSessionStore.Persistence? = nil
    ) {
        self.sourceID = sourceID
        self.baseURL = DaoLiYuAPIProtocol.serverBaseURL(
            host: host,
            port: port,
            useSSL: useSSL,
            basePath: basePath
        )
        self.username = username
        self.password = password
        self.sessionPersistence = sessionPersistence ?? (transport == nil ? .localKeychain : .none)
        if let transport {
            self.transport = transport
            self.ownedSessions = []
        } else {
            let session = Self.makeSession()
            let mediaSession = Self.makeMediaSession(configuration: session.configuration)
            self.transport = .urlSession(session, mediaSession: mediaSession)
            self.ownedSessions = [session, mediaSession]
        }
    }

    deinit { ownedSessions.forEach { $0.invalidateAndCancel() } }

    public func invalidateSession(purgePersisted: Bool = false) {
        didAttemptPersistenceLoad = false
        if purgePersisted {
            token = nil
            if let account = persistenceAccount { sessionPersistence.clearRecord(for: account) }
        } else {
            suppressPersistenceSync = true
            token = nil
            suppressPersistenceSync = false
        }
    }

    public func validateConnection() async throws -> Int {
        try await trackPage(skip: 0, take: 1).total
    }

    public func trackPage(skip: Int, take: Int, search: String? = nil) async throws -> DaoLiYuCatalogPage {
        guard skip >= 0, take > 0, take <= 500 else {
            throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.invalidPagination"))
        }
        var queryItems = [
            URLQueryItem(name: "skip", value: String(skip)),
            URLQueryItem(name: "take", value: String(take)),
        ]
        if let search = search?.trimmingCharacters(in: .whitespacesAndNewlines), !search.isEmpty {
            queryItems.append(URLQueryItem(name: "search", value: search))
        }
        let payload = try await authorizedJSON(
            path: "/tracks",
            queryItems: queryItems
        )
        guard let dictionary = payload as? [String: Any],
              let rawTracks = dictionary["items"] as? [[String: Any]],
              let total = daoLiYuInt(dictionary["total"]), total >= 0 else {
            throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.missingItemsOrTotal"))
        }
        let tracks = rawTracks.compactMap(DaoLiYuCatalogTrack.init(json:))
        guard tracks.count == rawTracks.count else {
            throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.unrecognizedItem"))
        }
        if skip == 0, search == nil { playlistTrackCache.removeAll(keepingCapacity: true) }
        for track in tracks { playlistTrackCache[track.id] = track.playlistTrack }
        return DaoLiYuCatalogPage(
            tracks: tracks,
            total: total,
            skip: daoLiYuInt(dictionary["skip"]) ?? skip,
            take: daoLiYuInt(dictionary["take"]) ?? take,
            rawCount: rawTracks.count
        )
    }

    public func searchTracks(query: String, limit: Int = ServerSearchAvailabilityPolicy.perSourceLimit) async throws -> [DaoLiYuCatalogTrack] {
        guard let trimmed = ServerSearchAvailabilityPolicy.normalizedQuery(query) else { return [] }
        let capped = max(1, min(limit, 500))
        let page = try await trackPage(skip: 0, take: capped, search: trimmed)
        return Array(page.tracks.prefix(capped))
    }

    public func track(id: String) async throws -> DaoLiYuCatalogTrack {
        let payload = try await authorizedJSON(
            path: "/tracks/\(Self.encodedPathComponent(id))"
        )
        let raw = (payload as? [String: Any])?["track"] as? [String: Any]
            ?? payload as? [String: Any]
        guard let raw, let track = DaoLiYuCatalogTrack(json: raw), track.id == id else {
            throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.unrecognizedTrackDetails"))
        }
        playlistTrackCache[id] = track.playlistTrack
        return track
    }

    public func preferredLyrics(trackPath: String) async throws -> String? {
        guard let id = DaoLiYuAPIProtocol.trackID(from: trackPath) else {
            throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.invalidTrackReference"))
        }
        let detail = try await track(id: id)
        return detail.synchronizedLyrics ?? detail.plainLyrics
    }

    public func fetchRange(trackPath: String, offset: Int64, length: Int64) async throws -> Data {
        guard length > 0,
              length <= Int64(Int.max),
              let id = DaoLiYuAPIProtocol.trackID(from: trackPath) else { return Data() }
        let rangeValue: String
        if offset < 0 {
            rangeValue = "bytes=-\(length)"
        } else {
            guard let exclusiveEnd = SafeByteRange.exclusiveEnd(offset: offset, length: length) else {
                return Data()
            }
            rangeValue = "bytes=\(offset)-\(exclusiveEnd - 1)"
        }

        for attempt in 0...1 {
            let request = try await authenticatedRequest(
                path: "/tracks/\(Self.encodedPathComponent(id))/download",
                headers: [
                    "Range": rangeValue,
                    "Accept-Encoding": "identity",
                    "Accept": "*/*",
                ]
            )
            let (data, response) = try await transport.mediaData(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.missingHTTPResponse"))
            }
            if Self.isOriginAuthenticationFailure(http, request: request), attempt == 0 {
                token = nil
                continue
            }
            if Self.isOriginAuthenticationFailure(http, request: request) {
                token = nil
                throw DaoLiYuServiceError.authenticationFailed
            }
            guard http.statusCode == 206 else {
                throw DaoLiYuServiceError.badServerResponse(http.statusCode)
            }
            guard HTTPByteRangeResponsePolicy.validatedTotalLength(
                contentRange: http.value(forHTTPHeaderField: "Content-Range"),
                contentLength: http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init),
                bodyLength: data.count,
                requestedOffset: offset,
                requestedLength: length
            ) != nil else {
                throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.invalidRangeResponse"))
            }
            return data
        }
        throw DaoLiYuServiceError.authenticationFailed
    }

    public func downloadTrack(trackPath: String) async throws -> URL {
        guard let id = DaoLiYuAPIProtocol.trackID(from: trackPath) else {
            throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.invalidTrackReference"))
        }
        for attempt in 0...1 {
            let request = try await authenticatedRequest(
                path: "/tracks/\(Self.encodedPathComponent(id))/download",
                headers: ["Accept": "*/*"]
            )
            let (temporaryURL, response) = try await transport.download(for: request)
            guard let http = response as? HTTPURLResponse else {
                try? FileManager.default.removeItem(at: temporaryURL)
                throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.missingHTTPResponse"))
            }
            if Self.isOriginAuthenticationFailure(http, request: request), attempt == 0 {
                token = nil
                try? FileManager.default.removeItem(at: temporaryURL)
                continue
            }
            guard (200...299).contains(http.statusCode) else {
                try? FileManager.default.removeItem(at: temporaryURL)
                if Self.isOriginAuthenticationFailure(http, request: request) {
                    token = nil
                    throw DaoLiYuServiceError.authenticationFailed
                }
                throw DaoLiYuServiceError.badServerResponse(http.statusCode)
            }
            return temporaryURL
        }
        throw DaoLiYuServiceError.authenticationFailed
    }

    /// 为 tvOS 返回经过真实两字节 Range 探测的 URL 与播放头。
    public func resolvedStream(trackPath: String) async throws -> ResolvedStream {
        _ = try await fetchRange(trackPath: trackPath, offset: 0, length: 2)
        guard let baseURL,
              let id = DaoLiYuAPIProtocol.trackID(from: trackPath),
              let url = DaoLiYuAPIProtocol.streamURL(serverBaseURL: baseURL, trackID: id),
              let token else {
            throw DaoLiYuServiceError.invalidURL
        }
        return ResolvedStream(url: url, headers: [
            "Authorization": "Bearer \(token)",
            "User-Agent": Self.userAgent,
        ])
    }

    /// 把一次播放记进服务器的播放记录,请求体和道理鱼网页端一致。这个接口 1.0.4 起才有,
    /// 旧服务器回 404,调用方按上报失败忽略即可。
    public func reportPlayback(trackPath: String, playedAt: Date = Date()) async throws {
        guard let id = DaoLiYuAPIProtocol.trackID(from: trackPath) else {
            throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.invalidTrackReference"))
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        try await postJSON(
            path: "/library/playback-history",
            body: ["trackId": id, "playedAt": formatter.string(from: playedAt)]
        )
    }

    // MARK: - 歌单

    /// 自己的歌单,不带曲目(`/playlists/web/mine`,Node 版 0.2.6 到 Go 版 1.0.4 都有)。只列自己的,
    /// 别人公开的不在里面,所以列出来的都能加歌。读不出 id 或重复的条目跳过,条数随结果报出。
    public func playlistIndex() async throws -> (playlists: [DaoLiYuPlaylistSummary], unreadableCount: Int) {
        let payload = try await authorizedJSON(path: "/playlists/web/mine")
        guard let rows = payload as? [Any] ?? (payload as? [String: Any])?["items"] as? [Any] else {
            throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.missingItemsOrTotal"))
        }
        var seen = Set<String>()
        let playlists = rows.compactMap { row -> DaoLiYuPlaylistSummary? in
            guard let json = row as? [String: Any],
                  let id = daoLiYuNonemptyString(json["id"]) ?? daoLiYuInt64(json["id"]).map(String.init),
                  seen.insert(id).inserted else { return nil }
            return DaoLiYuPlaylistSummary(id: id, name: daoLiYuNonemptyString(json["name"]) ?? "")
        }
        return (playlists, rows.count - playlists.count)
    }

    /// 歌单曲目 id,按服务端顺序一次给全(`/playlists/{id}/track-ids`,不分页)。
    public func playlistTrackIDs(id: String) async throws -> [String] {
        let payload = try await authorizedJSON(path: "/playlists/\(Self.encodedPathComponent(id))/track-ids")
        guard let items = (payload as? [String: Any])?["items"] as? [Any] else {
            throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.missingItemsOrTotal"))
        }
        return items.compactMap { daoLiYuNonemptyString($0) ?? daoLiYuInt64($0).map(String.init) }
    }

    private var playlistTrackCache: [String: ExternalPlaylistTrack] = [:]

    public func playlistTracks(ids: [String]) async throws -> [ExternalPlaylistTrack] {
        var tracks: [ExternalPlaylistTrack] = []
        for id in ids {
            try Task.checkCancellation()
            if let cached = playlistTrackCache[id] { tracks.append(cached); continue }
            do {
                tracks.append(try await track(id: id).playlistTrack)
            } catch let error where OperationCancellationPolicy.isCancellation(error) {
                throw CancellationError()
            } catch {
                tracks.append(ExternalPlaylistTrack(title: "", artists: [], externalID: id))
            }
        }
        return tracks
    }

    /// 自己的歌单逐个读曲目,读全一个就交出一个。某一份读不到只记进 `failedPlaylistIDs`。
    /// iPhone、Mac 的连接器与电视端共用这一份。
    public func playlistSnapshot(
        onPlaylist: (@Sendable (DaoLiYuPlaylist) async -> Void)? = nil
    ) async throws -> DaoLiYuPlaylistSnapshot {
        let index = try await playlistIndex()
        var playlists: [DaoLiYuPlaylist] = []
        var failed: Set<String> = []
        for summary in index.playlists {
            try Task.checkCancellation()
            let playlist: DaoLiYuPlaylist
            do {
                let ids = try await playlistTrackIDs(id: summary.id)
                playlist = DaoLiYuPlaylist(id: summary.id, name: summary.name, trackIDs: ids,
                                          tracks: try await playlistTracks(ids: ids))
            } catch let error where OperationCancellationPolicy.isCancellation(error) {
                throw CancellationError()
            } catch {
                failed.insert(summary.id)
                continue
            }
            playlists.append(playlist)
            await onPlaylist?(playlist)
        }
        return DaoLiYuPlaylistSnapshot(
            playlists: playlists,
            failedPlaylistIDs: failed,
            isIndexComplete: index.unreadableCount == 0
        )
    }

    /// 加到歌单末尾(`/playlists/{id}/tracks/batch`,不带 `startOrder`)。服务端跳过已在歌单里的;
    /// 有一首不在曲库里整批回 404。Go 版回 201 带新加的条目,Node 版回 200 带计数,只看状态码。
    public func addTracks(_ trackIDs: [String], toPlaylist id: String) async throws {
        guard !trackIDs.isEmpty else {
            throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.invalidTrackReference"))
        }
        try await postJSON(path: "/playlists/\(Self.encodedPathComponent(id))/tracks/batch", body: ["trackIds": trackIDs])
    }

    /// 带登录态 POST 一段 JSON;401/403 先换一次登录再试,只看状态码。
    private func postJSON(path: String, body: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        for attempt in 0...1 {
            var request = try await authenticatedRequest(
                path: path,
                headers: ["Content-Type": "application/json"]
            )
            request.httpMethod = "POST"
            request.httpBody = data
            let (_, response) = try await transport.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.missingHTTPResponse"))
            }
            if Self.isAuthenticationFailure(http.statusCode), attempt == 0 {
                token = nil
                continue
            }
            if Self.isAuthenticationFailure(http.statusCode) {
                token = nil
                throw DaoLiYuServiceError.authenticationFailed
            }
            guard (200...299).contains(http.statusCode) else {
                throw DaoLiYuServiceError.badServerResponse(http.statusCode)
            }
            return
        }
        throw DaoLiYuServiceError.authenticationFailed
    }

    private func authorizedJSON(
        path: String,
        queryItems: [URLQueryItem] = []
    ) async throws -> Any {
        for attempt in 0...1 {
            let request = try await authenticatedRequest(path: path, queryItems: queryItems)
            let (data, response) = try await transport.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.missingHTTPResponse"))
            }
            if Self.isAuthenticationFailure(http.statusCode), attempt == 0 {
                token = nil
                continue
            }
            if Self.isAuthenticationFailure(http.statusCode) {
                token = nil
                throw DaoLiYuServiceError.authenticationFailed
            }
            guard (200...299).contains(http.statusCode) else {
                throw DaoLiYuServiceError.badServerResponse(http.statusCode)
            }
            do {
                return try JSONSerialization.jsonObject(with: data)
            } catch {
                throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.responseNotJSON"))
            }
        }
        throw DaoLiYuServiceError.authenticationFailed
    }

    private func authenticatedRequest(
        path: String,
        queryItems: [URLQueryItem] = [],
        headers: [String: String] = [:]
    ) async throws -> URLRequest {
        try await ensureLoggedIn()
        guard let baseURL,
              let url = DaoLiYuAPIProtocol.endpointURL(
                serverBaseURL: baseURL,
                path: path,
                queryItems: queryItems
              ), let token else {
            throw DaoLiYuServiceError.invalidURL
        }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    private func ensureLoggedIn() async throws {
        if token?.isEmpty == false { return }
        if !didAttemptPersistenceLoad {
            didAttemptPersistenceLoad = true
            if let account = persistenceAccount, let saved = sessionPersistence.readRecord(for: account)?.token {
                suppressPersistenceSync = true
                token = saved
                suppressPersistenceSync = false
                return
            }
        }
        guard !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let password, !password.isEmpty else {
            throw DaoLiYuServiceError.missingCredential
        }
        guard let baseURL,
              let url = DaoLiYuAPIProtocol.endpointURL(
                serverBaseURL: baseURL,
                path: "/auth/login"
              ) else {
            throw DaoLiYuServiceError.invalidURL
        }
        let body = try JSONSerialization.data(
            withJSONObject: [
                "email": username,
                "username": username,
                "password": password,
            ],
            options: [.sortedKeys]
        )
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = body
        let (data, response) = try await transport.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.loginMissingHTTPResponse"))
        }
        if Self.isAuthenticationFailure(http.statusCode) {
            throw DaoLiYuServiceError.authenticationFailed
        }
        guard (200...299).contains(http.statusCode) else {
            throw DaoLiYuServiceError.badServerResponse(http.statusCode)
        }
        guard let dictionary = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = daoLiYuNonemptyString(dictionary["token"]) else {
            throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.loginMissingToken"))
        }
        token = value
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 120
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return StreamResolverSessionFactory.make(configuration: configuration)
    }

    static func makeMediaSession(configuration: URLSessionConfiguration) -> URLSession {
        URLSession(
            configuration: configuration,
            delegate: HTTPMediaRedirectStoppingDelegate(),
            delegateQueue: nil
        )
    }

    private static func isAuthenticationFailure(_ statusCode: Int) -> Bool {
        statusCode == 401 || statusCode == 403
    }

    /// 跨源 302 到外部对象存储 / CDN 后返回的 401/403 是外链失效或被拒，
    /// 不是本源登录令牌过期，不应清空道理鱼 token 或重登。
    private static func isOriginAuthenticationFailure(
        _ response: HTTPURLResponse,
        request: URLRequest
    ) -> Bool {
        guard isAuthenticationFailure(response.statusCode) else { return false }
        guard let requestURL = request.url, let responseURL = response.url else { return true }
        return HTTPRedirectSecurityPolicy.allows(from: requestURL, to: responseURL)
    }

    private static func encodedPathComponent(_ value: String) -> String {
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
        )
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

private func daoLiYuNonemptyString(_ value: Any?) -> String? {
    guard let string = value as? String else { return nil }
    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

private func daoLiYuInt(_ value: Any?) -> Int? {
    if let value = value as? Int { return value }
    if let value = value as? NSNumber { return value.intValue }
    if let value = value as? String { return Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) }
    return nil
}

private func daoLiYuInt64(_ value: Any?) -> Int64? {
    if let value = value as? Int64 { return value }
    if let value = value as? NSNumber { return value.int64Value }
    if let value = value as? String { return Int64(value.trimmingCharacters(in: .whitespacesAndNewlines)) }
    return nil
}

/// 只收有限值(C3):字符串 "NaN"、"Infinity"、"1e400" 也能被 `Double(_:)` 读成数,时长就成了 NaN,日期成了无穷大。
private func daoLiYuDouble(_ value: Any?) -> Double? {
    if let value = value as? Double { return value.isFinite ? value : nil }
    if let value = value as? NSNumber { return value.doubleValue.isFinite ? value.doubleValue : nil }
    if let value = value as? String { return Double(value.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isFinite ? $0 : nil } }
    return nil
}
