import Foundation

public enum SongloftServiceError: Error, LocalizedError, Sendable, Equatable {
    case missingCredential, invalidURL, authenticationFailed, invalidResponse
    case badServerResponse(Int)

    public var errorDescription: String? {
        switch self {
        case .missingCredential: PMString("error.songloft.missingCredential")
        case .invalidURL: PMString("error.songloft.invalidURL")
        case .authenticationFailed: PMString("error.songloft.authenticationFailed")
        case .invalidResponse: PMString("error.songloft.invalidResponse")
        case .badServerResponse(let status): PMString("error.songloft.http", String(status))
        }
    }
}

public struct SongloftRequestTransport: Sendable {
    public typealias DataLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    public typealias DownloadLoader = @Sendable (URLRequest) async throws -> (URL, URLResponse)
    let data: DataLoader
    let download: DownloadLoader

    public init(data: @escaping DataLoader, download: @escaping DownloadLoader) {
        self.data = data
        self.download = download
    }
}

public struct SongloftPlaylistSongIDs: Sendable {
    public let ids: [Int64]
    /// 写坏而跳过的项数; 不为 0 时这份清单证明不了哪首歌被移出去了。
    public let unreadableCount: Int
}

public actor SongloftServiceClient {
    private struct Tokens: Decodable, Sendable {
        let accessToken: String
        let refreshToken: String
        let expiresIn: Double
    }
    private struct Session: Sendable {
        let tokens: Tokens
        var expiresAt: Date
    }
    /// 歌单曲目照单全收: 同一首歌可以出现多次, 自报总数对不上(刚删的歌还算着)
    /// 也不作废整份歌单, 只丢掉不可能是曲目的 id。逐项读: 某一项写成 null、小数
    /// 或别的类型只丢它自己, 记进 `unreadableCount`。
    private struct PlaylistIDList: Decodable, Sendable {
        let values: [Int64]
        let unreadableCount: Int

        enum CodingKeys: String, CodingKey { case ids }

        private struct LossyID: Decodable {
            let value: Int64?
            init(from decoder: Decoder) throws {
                let container = try? decoder.singleValueContainer()
                value = (try? container?.decode(Int64.self))
                    ?? (try? container?.decode(String.self)).flatMap { Int64($0) }
            }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let entries = try container.decodeIfPresent([LossyID].self, forKey: .ids) ?? []
            let readable = entries.compactMap(\.value)
            values = readable.filter { $0 > 0 }
            unreadableCount = entries.count - readable.count
        }
    }
    private struct PlaylistPage: Decodable, Sendable {
        let playlists: [LossyPlaylist]?
        let total: Int
        let offset: Int
        let limit: Int
    }
    private struct LossyPlaylist: Decodable, Sendable {
        let playlist: SongloftPlaylist?
        init(from decoder: Decoder) throws {
            let playlist = try? SongloftPlaylist(from: decoder)
            self.playlist = playlist.flatMap { $0.id > 0 ? $0 : nil }
        }
    }
    private struct Lyrics: Decodable, Sendable {
        let lyric: String?
        let tlyric: String?
        let rlyric: String?
        let lxlyric: String?
    }

    public let baseURL: URL?
    let username: String
    let sourceID: String
    var playlistWriteIDs: Set<Int64> = []
    private let password: String?
    private let transport: SongloftRequestTransport
    private let ownedSession: URLSession?
    private let sessionPersistence: SourceLoginSessionStore.Persistence
    private var didAttemptPersistenceLoad = false
    private var session: Session?
    private var authTask: (id: UUID, task: Task<Session, Error>)?
    private var sessionGeneration = UUID()
    /// Set by a whole-library `catalog()` walk that saw the library move.
    private var catalogDriftObserved = false

    private var persistenceAccount: SourceLoginSessionStore.Account? {
        guard let password, !password.isEmpty else { return nil }
        return SourceLoginSessionStore.Account(
            sourceID: sourceID, username: username, secret: password,
            qualifiers: ["songloft", baseURL?.absoluteString ?? ""]
        )
    }

    /// Whether a whole-library `catalog()` walk since the last call saw the
    /// library move. Such a walk may add and update songs but must not prune.
    public func takeCatalogDriftObservation() -> Bool {
        defer { catalogDriftObserved = false }
        return catalogDriftObserved
    }

    public init(source: MusicSource, credential: SourceCredential?, transport: SongloftRequestTransport? = nil,
                sessionPersistence: SourceLoginSessionStore.Persistence? = nil) {
        baseURL = SongloftAPIProtocol.serverBaseURL(
            host: source.host ?? "", port: source.port, useSSL: source.useSsl, basePath: source.basePath
        )
        sourceID = source.id
        username = credential?.username ?? source.username ?? ""
        password = credential?.password
        self.sessionPersistence = sessionPersistence ?? (transport == nil ? .localKeychain : .none)
        if let transport {
            self.transport = transport
            ownedSession = nil
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 60
            configuration.timeoutIntervalForResource = 600
            configuration.httpMaximumConnectionsPerHost = 4
            configuration.httpCookieStorage = nil
            configuration.urlCredentialStorage = nil
            let session = StreamResolverSessionFactory.make(configuration: configuration)
            self.transport = SongloftRequestTransport(
                data: { try await StreamResolverHTTPTransport.data(for: $0, session: session) },
                download: { try await StreamResolverHTTPTransport.download(for: $0, session: session) }
            )
            ownedSession = session
        }
    }

    deinit { ownedSession?.invalidateAndCancel() }

    public func invalidateSession(purgePersisted: Bool = false) {
        sessionGeneration = UUID()
        authTask?.task.cancel()
        authTask = nil
        session = nil
        didAttemptPersistenceLoad = false
        if purgePersisted, let account = persistenceAccount { sessionPersistence.clearRecord(for: account) }
    }

    public func validateConnection() async throws -> Int {
        let page = try await trackPage(offset: 0, limit: 1)
        var validation = SongloftCatalogPagination()
        _ = try validation.accept(page, requestedLimit: 1)
        return page.total
    }

    public func trackPage(offset: Int, limit: Int = SongloftAPIProtocol.pageSize, keyword: String? = nil, type: String? = nil) async throws -> SongloftTrackPage {
        guard offset >= 0, limit > 0, limit <= 100_000 else { throw SongloftServiceError.invalidResponse }
        var query = Self.catalogQuery + [
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        if let keyword, !keyword.isEmpty { query.append(URLQueryItem(name: "keyword", value: keyword)) }
        if let type { query.append(URLQueryItem(name: "type", value: type)) }
        let page: SongloftTrackPage = try await json(path: "/songs", query: query)
        if offset == 0, keyword == nil, type == nil { playlistTrackCache.removeAll(keepingCapacity: true) }
        for track in page.tracks { cachePlaylistTrack(track) }
        return page
    }

    public func track(id: Int64) async throws -> SongloftTrack {
        guard id > 0 else { throw SongloftServiceError.invalidResponse }
        let result: SongloftTrack = try await json(path: "/songs/\(id)")
        guard result.id == id else { throw SongloftServiceError.invalidResponse }
        cachePlaylistTrack(result)
        return result
    }

    public func catalog(type: String? = nil) -> AsyncThrowingStream<SongloftTrack, Error> {
        catalog(type: type) { $0 }
    }

    /// 按消费者的速度翻页。即使写入曲库比请求慢，也只暂存尚未消费完的一页。
    public func catalog<T: Sendable>(
        type: String? = nil, transform: @escaping @Sendable (SongloftTrack) throws -> T?
    ) -> AsyncThrowingStream<T, Error> {
        let cursor = SongloftCatalogCursor(client: self, type: type)
        return AsyncThrowingStream(unfolding: {
            while let track = try await cursor.next() {
                if let output = try transform(track) { return output }
            }
            return nil
        })
    }

    func recordCatalogDrift() { catalogDriftObserved = true }

    private static let catalogQuery = [
        URLQueryItem(name: "sort", value: "id"),
        URLQueryItem(name: "order", value: "asc"),
        // Hidden playlists must not silently remove otherwise valid songs from a whole-library scan.
        URLQueryItem(name: "exclude_playlist_labels", value: "none"),
    ]

    public func playlists() async throws -> [SongloftPlaylist] {
        try await playlistIndex().playlists
    }

    /// 歌单列表读两遍, 两遍的歌单 id 一致才算没在翻页中途变过; 歌单名、曲目数、
    /// 更新时间这期间变了不要紧。读不出的条目不作废整份列表, 只报出条数:
    /// 不在列表里的镜像也可能只是没读出来, 调用方不能据此删除。
    public func playlistIndex() async throws -> (playlists: [SongloftPlaylist], unreadableCount: Int) {
        let first = try await playlistSnapshot()
        let second = try await playlistSnapshot()
        guard second.playlists.map(\.id) == first.playlists.map(\.id),
              second.unreadableCount == first.unreadableCount else { throw SongloftServiceError.invalidResponse }
        return first
    }

    private func playlistSnapshot() async throws -> (playlists: [SongloftPlaylist], unreadableCount: Int) {
        var values: [SongloftPlaylist] = []
        var listed = 0
        var expectedTotal: Int?
        var seen: Set<Int64> = []
        while true {
            try Task.checkCancellation()
            let page: PlaylistPage = try await json(path: "/playlists", query: [
                URLQueryItem(name: "offset", value: String(listed)),
                URLQueryItem(name: "limit", value: String(SongloftAPIProtocol.pageSize)),
                URLQueryItem(name: "type", value: "normal"),
            ])
            let items = page.playlists ?? []
            guard page.total >= 0, page.offset == listed, page.limit == SongloftAPIProtocol.pageSize,
                  expectedTotal == nil || expectedTotal == page.total,
                  items.count <= SongloftAPIProtocol.pageSize, items.count <= page.total - listed else {
                throw SongloftServiceError.invalidResponse
            }
            expectedTotal = page.total
            for item in items.compactMap(\.playlist) {
                // 同一个歌单出现两次说明翻页错位了, 这一轮作废重来。
                guard seen.insert(item.id).inserted else { throw SongloftServiceError.invalidResponse }
                values.append(item)
            }
            listed += items.count
            if listed == page.total { return (values, listed - values.count) }
            guard items.count == SongloftAPIProtocol.pageSize else { throw SongloftServiceError.invalidResponse }
        }
    }

    public func playlistSongIDs(id: Int64) async throws -> [Int64] {
        try await playlistSongIDList(id: id).ids
    }

    private var playlistTrackCache: [Int64: ExternalPlaylistTrack] = [:]

    private func cachePlaylistTrack(_ track: SongloftTrack) {
        if playlistTrackCache.count >= SongloftAPIProtocol.pageSize * 2 {
            playlistTrackCache.removeAll(keepingCapacity: true)
        }
        playlistTrackCache[track.id] = track.playlistTrack
    }

    public func playlistTracks(ids: [Int64], playlistID: Int64? = nil) async throws -> [ExternalPlaylistTrack] {
        if let playlistID, !ids.isEmpty, ids.contains(where: { playlistTrackCache[$0] == nil }) {
            do {
                return try await orderedPlaylistTracks(playlistID: playlistID, ids: ids)
            } catch let error where OperationCancellationPolicy.isCancellation(error) {
                throw CancellationError()
            } catch SongloftServiceError.badServerResponse(404), SongloftServiceError.badServerResponse(405),
                    SongloftServiceError.invalidResponse {
                // 老版本或歌单刚改过，仍按已经取到的成员顺序补齐元数据。
            }
        }
        // 列表改动或批量端点不可用时仍保留每个成员 ID，限制逐首补查，避免大歌单触发成千上万次请求。
        var remainingDetails = 64
        var tracks: [ExternalPlaylistTrack] = []
        for id in ids {
            try Task.checkCancellation()
            if let cached = playlistTrackCache[id] { tracks.append(cached); continue }
            guard remainingDetails > 0 else {
                tracks.append(ExternalPlaylistTrack(title: "", artists: [], externalID: String(id)))
                continue
            }
            remainingDetails -= 1
            do {
                tracks.append(try await track(id: id).playlistTrack)
            } catch let error where OperationCancellationPolicy.isCancellation(error) {
                throw CancellationError()
            } catch {
                tracks.append(ExternalPlaylistTrack(title: "", artists: [], externalID: String(id)))
            }
        }
        return tracks
    }

    public func playlistSongIDList(id: Int64) async throws -> SongloftPlaylistSongIDs {
        guard id > 0 else { throw SongloftServiceError.invalidResponse }
        let result: PlaylistIDList = try await json(path: "/playlists/\(id)/song-ids", query: [
            URLQueryItem(name: "sort", value: "position"), URLQueryItem(name: "order", value: "asc"),
        ])
        return SongloftPlaylistSongIDs(ids: result.values, unreadableCount: result.unreadableCount)
    }

    public func playlist(id: Int64) async throws -> SongloftPlaylist {
        guard id > 0 else { throw SongloftServiceError.invalidResponse }
        return try await json(path: "/playlists/\(id)")
    }

    /// 加到歌单末尾, 收藏(`setFavorite`)用的就是这个接口。去重与回读确认由调用方做。
    public func addSongs(_ songIDs: [Int64], toPlaylist id: Int64) async throws {
        guard playlistWriteIDs.insert(id).inserted else { throw SongloftPlaylistWriteError.changed }
        defer { playlistWriteIDs.remove(id) }
        guard id > 0, !songIDs.isEmpty, songIDs.allSatisfy({ $0 > 0 }) else {
            throw SongloftServiceError.invalidResponse
        }
        _ = try await data(
            path: "/playlists/\(id)/songs",
            method: "POST",
            body: JSONEncoder().encode(["song_ids": songIDs])
        )
    }

    public func favorites() async throws -> [Int64] {
        try await favoriteSongIDList().ids
    }

    public func favoriteSongIDList() async throws -> SongloftPlaylistSongIDs {
        let playlist: SongloftPlaylist = try await json(path: "/playlists/1")
        guard playlist.isFavorite else { throw SongloftServiceError.invalidResponse }
        return try await playlistSongIDList(id: playlist.id)
    }

    public func setFavorite(id: Int64, isFavorite: Bool) async throws -> SongloftPlaylistSongIDs {
        guard id > 0 else { throw SongloftServiceError.invalidResponse }
        let existing = try await favorites()
        if existing.contains(id) != isFavorite {
            _ = try await data(
                path: isFavorite ? "/playlists/1/songs" : "/playlists/1/songs/\(id)",
                method: isFavorite ? "POST" : "DELETE",
                body: isFavorite ? JSONEncoder().encode(["song_ids": [id]]) : nil
            )
        }
        let confirmed = try await favoriteSongIDList()
        guard confirmed.ids.contains(id) == isFavorite else { throw SongloftServiceError.invalidResponse }
        return confirmed
    }

    public func preferredLyrics(trackPath: String) async throws -> String? {
        guard let id = SongloftAPIProtocol.trackID(from: trackPath) else { throw SongloftServiceError.invalidResponse }
        do {
            let value: Lyrics = try await json(path: "/songs/\(id)/lyric")
            let wordLyrics = value.lxlyric.flatMap { text in
                LyricsContentParser.parse(text).contains { $0.syllables?.isEmpty == false } ? text : nil
            }
            let candidates = [wordLyrics, value.lyric, value.rlyric, value.tlyric]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard let primary = candidates.first else { return nil }
            var lines = LyricsContentParser.parseText(primary)
            for index in lines.indices { lines[index].id = "songloft:\(id):\(index)" }
            if let translation = value.tlyric, translation != primary {
                let translations = LyricsContentParser.parse(translation)
                for index in lines.indices where lines[index].isSynchronized {
                    if let paired = translations.first(where: { abs($0.timestamp - lines[index].timestamp) < 0.02 }) {
                        lines[index].manualTranslation = LyricManualTranslation(
                            id: "songloft:\(id):translation:\(index)", text: paired.text, source: .embeddedField)
                    }
                }
            }
            if let romanization = value.rlyric, romanization != primary {
                // A romanized track reads the original out loud; it matches no
                // target language, so it must not be offered as a translation.
                let romanized = LyricsContentParser.parse(romanization)
                for index in lines.indices where lines[index].isSynchronized {
                    if let paired = romanized.first(where: { abs($0.timestamp - lines[index].timestamp) < 0.02 }) {
                        lines[index].romanization = paired.text
                    }
                }
            }
            return try SourceLyricsDocument.encode(lines)
        } catch SongloftServiceError.badServerResponse(404) { return nil }
    }

    public func reportPlayback(trackPath: String, submission: Bool) async throws {
        guard let id = SongloftAPIProtocol.trackID(from: trackPath) else { throw SongloftServiceError.invalidResponse }
        let playlistID = submission ? nil : SongloftPlaybackContext.playlistID(sourceID: sourceID, trackID: id)
        try await reportPlayback(trackID: id, submission: submission, playlistID: playlistID)
    }

    private static let originalAudioQuery = [URLQueryItem(name: "normalize", value: "0")]

    public func fetchRange(trackPath: String, offset: Int64, length: Int64) async throws -> Data {
        guard let id = SongloftAPIProtocol.trackID(from: trackPath), length > 0,
              length <= Int64(Int.max) else { throw SongloftServiceError.invalidResponse }
        let range: String
        if offset < 0 { range = "bytes=-\(length)" }
        else {
            guard let end = SafeByteRange.exclusiveEnd(offset: offset, length: length) else {
                throw SongloftServiceError.invalidResponse
            }
            range = "bytes=\(offset)-\(end - 1)"
        }
        let (body, response) = try await data(path: "/songs/\(id)/play", query: Self.originalAudioQuery,
            headers: ["Range": range, "Accept-Encoding": "identity"])
        switch response.statusCode {
        case 206:
            guard HTTPByteRangeResponsePolicy.validatedTotalLength(
                contentRange: response.value(forHTTPHeaderField: "Content-Range"),
                contentLength: response.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init),
                bodyLength: body.count, requestedOffset: offset, requestedLength: length
            ) != nil else { throw SongloftServiceError.invalidResponse }
            return body
        case 200:
            let mime = response.mimeType?.lowercased() ?? ""
            guard !mime.contains("json"), !mime.contains("html"), !mime.contains("mpegurl") else {
                throw SongloftServiceError.invalidResponse
            }
            // 服务器（或前面的反代）不认 Range、回了整个文件：整首比要的这一段还短就是答案；
            // 否则报「不认 Range」，离线下载、预取认得这个错，会改成整首下载，不再按块读到报错。
            guard HTTPByteRangeResponsePolicy.acceptsWholeResourceResponse(
                bodyLength: body.count, requestedOffset: offset, requestedLength: length
            ) else { throw SpeculativeRangeReadError.rangeUnsupported }
            return body
        default:
            throw SongloftServiceError.invalidResponse
        }
    }

    public func downloadTrack(trackPath: String) async throws -> URL {
        guard let id = SongloftAPIProtocol.trackID(from: trackPath) else { throw SongloftServiceError.invalidResponse }
        return try await download(path: "/songs/\(id)/play", query: Self.originalAudioQuery, audio: true)
    }

    public func artworkData(reference: String, maximumBytes: Int) async throws -> Data? {
        guard maximumBytes > 0, let path = SongloftAPIProtocol.coverEndpoint(reference: reference) else {
            throw SongloftServiceError.invalidResponse
        }
        do {
            let file = try await download(path: path)
            defer { try? FileManager.default.removeItem(at: file) }
            let size = (try file.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
            guard size > 0, size <= maximumBytes else { throw SongloftServiceError.invalidResponse }
            return try Data(contentsOf: file)
        } catch SongloftServiceError.badServerResponse(404) { return nil }
    }

    public func resolvedStream(trackPath: String) async throws -> ResolvedStream {
        guard let id = SongloftAPIProtocol.trackID(from: trackPath) else { throw SongloftServiceError.invalidResponse }
        // A HEAD request checks both authentication and item availability without counting byte probes as plays.
        _ = try await data(path: "/songs/\(id)/play", method: "HEAD", query: Self.originalAudioQuery)
        let request = try await request(path: "/songs/\(id)/play", query: Self.originalAudioQuery)
        return ResolvedStream(url: request.url!, headers: ["Authorization": request.value(forHTTPHeaderField: "Authorization")!])
    }

    public func radioURL(id: Int64) async throws -> URL {
        let item = try await track(id: id)
        guard item.isRadio else { throw SongloftServiceError.invalidResponse }
        let token = try await accessToken()
        guard let baseURL, let url = SongloftAPIProtocol.endpoint(baseURL: baseURL,
            path: "/songs/\(id)/play\(item.usesHLS ? ".m3u8" : "")", query: [
                URLQueryItem(name: "access_token", value: token),
            ]) else { throw SongloftServiceError.invalidURL }
        return url
    }

    public func libraryRoot() async throws -> String? {
        struct FolderRoot: Decodable, Sendable { let musicPath: String? }
        do {
            let root: FolderRoot = try await json(path: "/songs/folders")
            return root.musicPath
        } catch SongloftServiceError.badServerResponse(400) { return nil }
        catch SongloftServiceError.badServerResponse(404) { return nil }
    }

    func json<T: Decodable & Sendable>(path: String, query: [URLQueryItem] = []) async throws -> T {
        let (body, _) = try await data(path: path, query: query)
        do { return try SongloftAPIProtocol.decoder().decode(T.self, from: body) }
        catch { throw SongloftServiceError.invalidResponse }
    }

    func data(path: String, method: String = "GET", query: [URLQueryItem] = [],
                      headers: [String: String] = [:], body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        for attempt in 0...1 {
            var request = try await request(path: path, query: query)
            request.httpMethod = method
            if path.hasSuffix("/playback-progress") { request.timeoutInterval = 5 }
            request.httpBody = body
            if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
            let (body, response) = try await transport.data(request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw SongloftServiceError.invalidResponse }
            if http.statusCode == 401, attempt == 0 {
                expireRejectedSession(request)
                continue
            }
            try Self.validate(http)
            return (body, http)
        }
        throw SongloftServiceError.authenticationFailed
    }

    private func download(path: String, query: [URLQueryItem] = [], audio: Bool = false) async throws -> URL {
        for attempt in 0...1 {
            var request = try await request(path: path, query: query)
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let (file, response) = try await transport.download(request)
            do {
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse else { throw SongloftServiceError.invalidResponse }
                if http.statusCode == 401, attempt == 0 {
                    expireRejectedSession(request)
                    try? FileManager.default.removeItem(at: file)
                    continue
                }
                try Self.validate(http)
                let size = (try file.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
                guard http.statusCode == 200, size > 0,
                      http.expectedContentLength < 0 || http.expectedContentLength == Int64(size) else {
                    throw SongloftServiceError.invalidResponse
                }
                let mime = http.mimeType?.lowercased() ?? ""
                if audio && (mime.contains("json") || mime.contains("html") || mime.contains("mpegurl")) {
                    throw SongloftServiceError.invalidResponse
                }
                return file
            } catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
        }
        throw SongloftServiceError.authenticationFailed
    }

    private func request(path: String, query: [URLQueryItem]) async throws -> URLRequest {
        let token = try await accessToken()
        guard let baseURL, let url = SongloftAPIProtocol.endpoint(baseURL: baseURL, path: path, query: query) else {
            throw SongloftServiceError.invalidURL
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("Primuse/1.0", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func expireRejectedSession(_ request: URLRequest) {
        // A late 401 from an old request must not invalidate another request's refreshed session.
        if let current = session, request.value(forHTTPHeaderField: "Authorization") == "Bearer \(current.tokens.accessToken)" {
            self.session?.expiresAt = .distantPast
            if let account = persistenceAccount {
                sessionPersistence.writeRecord(
                    .init(token: current.tokens.accessToken, refreshToken: current.tokens.refreshToken, expiresAt: .distantPast),
                    for: account
                )
            }
        }
    }

    private func accessToken() async throws -> String {
        try Task.checkCancellation()
        if session == nil, !didAttemptPersistenceLoad {
            didAttemptPersistenceLoad = true
            if let account = persistenceAccount,
               let record = sessionPersistence.readRecord(for: account),
               let refresh = record.refreshToken, !refresh.isEmpty,
               let expiresAt = record.expiresAt {
                let remaining = max(0, expiresAt.timeIntervalSinceReferenceDate - Date().timeIntervalSinceReferenceDate)
                session = Session(tokens: Tokens(accessToken: record.token, refreshToken: refresh, expiresIn: remaining), expiresAt: expiresAt)
            }
        }
        if let session, session.expiresAt.timeIntervalSinceNow > 30 { return session.tokens.accessToken }
        let generation = sessionGeneration
        let pending: (id: UUID, task: Task<Session, Error>)
        if let authTask { pending = authTask }
        else {
            let refresh = session?.tokens.refreshToken
            pending = (UUID(), Task { try await self.authenticate(refreshToken: refresh) })
            authTask = pending
        }
        do {
            let value = try await pending.task.value
            // Invalidating a source while login is in flight must never resurrect its session.
            guard generation == sessionGeneration else { throw CancellationError() }
            if authTask?.id == pending.id {
                session = value
                authTask = nil
                if let account = persistenceAccount {
                    sessionPersistence.writeRecord(
                        .init(token: value.tokens.accessToken, refreshToken: value.tokens.refreshToken, expiresAt: value.expiresAt),
                        for: account
                    )
                }
            }
            guard let session else { throw CancellationError() }
            try Task.checkCancellation()
            return session.tokens.accessToken
        } catch {
            if authTask?.id == pending.id { authTask = nil }
            throw error
        }
    }

    private func authenticate(refreshToken: String?) async throws -> Session {
        if let refreshToken {
            do { return try await authenticate(path: "/auth/refresh", body: ["refresh_token": refreshToken]) }
            catch SongloftServiceError.authenticationFailed { /* A revoked refresh token requires a new login. */ }
        }
        guard !username.isEmpty, let password, !password.isEmpty else { throw SongloftServiceError.missingCredential }
        return try await authenticate(path: "/auth/login", body: ["username": username, "password": password])
    }

    private func authenticate(path: String, body: [String: String]) async throws -> Session {
        guard let baseURL, let url = SongloftAPIProtocol.endpoint(baseURL: baseURL, path: path) else {
            throw SongloftServiceError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Primuse/1.0", forHTTPHeaderField: "User-Agent")
        let (body, response) = try await transport.data(request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw SongloftServiceError.invalidResponse }
        try Self.validate(http)
        guard let tokens = try? SongloftAPIProtocol.decoder().decode(Tokens.self, from: body),
              !tokens.accessToken.isEmpty, !tokens.refreshToken.isEmpty,
              tokens.expiresIn.isFinite, tokens.expiresIn > 0 else { throw SongloftServiceError.invalidResponse }
        return Session(tokens: tokens, expiresAt: Date().addingTimeInterval(tokens.expiresIn))
    }

    private static func validate(_ response: HTTPURLResponse) throws {
        if response.statusCode == 401 { throw SongloftServiceError.authenticationFailed }
        guard (200...299).contains(response.statusCode) else { throw SongloftServiceError.badServerResponse(response.statusCode) }
    }
}
