import Foundation
import PrimuseKit

actor MusicBrainzScraper: AlbumMusicScraper {
    let type = MusicScraperType.musicBrainz

    private let session: URLSession
    static let servicePolicy = RequestQuota.Service.musicBrainz.policy
    private static let quota = RequestQuota.musicBrainz(for: URL(string: "https://musicbrainz.org/ws/2/")!)!
    private let requestExecutor: RequestExecutor?
    private let quotaRegistry: RequestQuotaRegistry
    private var aliasesByArtist: [String: [String]] = [:]
    private var aliasesByRecording: [String: [String]] = [:]
    /// 取详情和取封面都按同一个地址查录音，一分钟内只查一次。
    private let recordings = ScraperResponseCache()

    init(
        session: URLSession? = nil,
        requestExecutor: RequestExecutor? = nil,
        quotaRegistry: RequestQuotaRegistry = .shared
    ) {
        self.requestExecutor = requestExecutor
        self.quotaRegistry = quotaRegistry
        if let session { self.session = session; return }
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.httpAdditionalHeaders = ["User-Agent": "Primuse/1.0 (iOS Music Player)"]
        self.session = URLSession(configuration: config)
    }

    func isCoolingDown() async -> Bool {
        if let requestExecutor {
            if await requestExecutor.isCoolingDown { return true }
        } else if await quotaRegistry.isCoolingDown(for: Self.quota) { return true }
        return await ScraperRequestPool.shared.isCoolingDown(for: .resource(type.rawValue))
    }

    // MARK: - MusicScraper

    func cooldownRemaining() async -> TimeInterval {
        let api = if let requestExecutor { await requestExecutor.cooldownRemaining }
            else { await quotaRegistry.cooldownRemaining(for: Self.quota) }
        return max(api, await ScraperRequestPool.shared.cooldownRemaining(for: .resource(type.rawValue)))
    }

    func search(query: String, artist: String?, album: String?, limit: Int) async throws -> ScraperSearchResult {
        var queryParts = [Self.literalClause(field: "recording", value: query)]
        if let artist, !artist.isEmpty {
            queryParts.append(Self.literalClause(field: "artist", value: artist))
        }
        if let album, !album.isEmpty {
            queryParts.append(Self.literalClause(field: "release", value: album))
        }

        var components = URLComponents(string: "https://musicbrainz.org/ws/2/recording/")
        components?.queryItems = [
            URLQueryItem(name: "query", value: queryParts.joined(separator: " AND ")),
            URLQueryItem(name: "fmt", value: "json"),
            URLQueryItem(name: "limit", value: String(min(max(limit, 1), 100)))
        ]
        guard let url = components?.url else {
            return .empty(.musicBrainz)
        }

        let data = try await throttledRequest(url: url)
        var result = try JSONDecoder().decode(MBRecordingSearchResult.self, from: data)
        if result.recordings?.isEmpty != false {
            let split = MediaMetadataTextRepair.fileNameIdentity(fromBaseName: query)
            let fallbackTitle = split.flatMap { split in
                ExternalTrackMatchPolicy.splitTitle(split.title).markers.isEmpty ? split.title : nil
            } ?? query
            // Artist aliases are not reliably indexed by the recording search.
            // Retrieve by title, then verify the artist's official alias list.
            if artist?.isEmpty == false || fallbackTitle != query || album?.isEmpty == false {
                components?.queryItems = [
                    URLQueryItem(name: "query", value: Self.literalClause(field: "recording", value: fallbackTitle)),
                    URLQueryItem(name: "fmt", value: "json"),
                    URLQueryItem(name: "limit", value: String(min(max(limit, 1), 100)))
                ]
                if let retryURL = components?.url {
                    let retryData = try await throttledRequest(url: retryURL)
                    result = try JSONDecoder().decode(MBRecordingSearchResult.self, from: retryData)
                }
            }
        }
        var items: [ScraperSearchItem] = []
        var remainingAliasLookups = 3
        for rec in result.recordings ?? [] {
            var aliases = rec.artistCredit?.compactMap { $0.artist?.name } ?? []
            if artist?.isEmpty == false,
               !ScraperIdentity.artistMatches(artist, rec.primaryArtistName, aliases: aliases),
               let artistID = rec.artistCredit?.first?.artist?.id,
               UUID(uuidString: artistID) != nil {
                if let cached = aliasesByArtist[artistID] {
                    aliases += cached
                } else if remainingAliasLookups > 0 {
                    remainingAliasLookups -= 1
                    let url = URL(string: "https://musicbrainz.org/ws/2/artist/\(artistID)?inc=aliases&fmt=json")!
                    let data = try await throttledRequest(url: url)
                    let identity = try JSONDecoder().decode(MBArtist.self, from: data)
                    let names = [identity.name].compactMap { $0 } + (identity.aliases?.map(\.name) ?? [])
                    if aliasesByArtist.count >= 200 { aliasesByArtist.removeAll(keepingCapacity: true) }
                    aliasesByArtist[artistID] = names
                    aliases += names
                }
            }
            if aliasesByRecording.count >= 500 { aliasesByRecording.removeAll(keepingCapacity: true) }
            aliasesByRecording[rec.id] = aliases
            items.append(ScraperSearchItem(
                externalId: rec.id,
                source: .musicBrainz,
                title: rec.title ?? "",
                artist: rec.primaryArtistName,
                album: rec.releases?.first?.title,
                year: rec.releaseYear, releaseDateTag: ArtistReleaseDate.detailTag(from: rec.releases?.first?.date),
                durationMs: rec.length,
                genres: rec.tags?.compactMap(\.name), artistAliases: aliases
            ))
        }
        return ScraperSearchResult(items: items, source: .musicBrainz)
    }

    /// MusicBrainz search uses Lucene syntax. Quote user text and escape every
    /// Lucene metacharacter before URLComponents performs transport encoding.
    private nonisolated static func literalClause(field: String, value: String) -> String {
        let special = CharacterSet(charactersIn: #"+-&|!(){}[]^\"~*?:\/"#)
        var escaped = ""
        for scalar in value.unicodeScalars {
            if special.contains(scalar) {
                escaped.append("\\")
            }
            escaped.append(Character(scalar))
        }
        return "\(field):\"\(escaped)\""
    }

    func getDetail(externalId: String) async throws -> ScraperDetail? {
        guard let url = Self.recordingURL(externalId) else { return nil }
        let data = try await throttledRequest(url: url, cache: recordings)
        let rec = try JSONDecoder().decode(MBRecording.self, from: data)

        return ScraperDetail(
            externalId: rec.id,
            source: .musicBrainz,
            title: rec.title ?? "",
            artist: rec.primaryArtistName,
            album: rec.releases?.first?.title,
            year: rec.releaseYear, releaseDateTag: ArtistReleaseDate.detailTag(from: rec.releases?.first?.date),
            genres: rec.tags?.compactMap(\.name),
            artistAliases: aliasesByRecording[rec.id] ?? []
        )
    }

    func getCoverArt(externalId: String) async throws -> [ScraperCoverResult] {
        // 先取录音找到发行 ID。和取详情查同一个地址，刚取过详情就不再发请求。
        guard let url = Self.recordingURL(externalId) else { return [] }
        let data = try await throttledRequest(url: url, cache: recordings)
        let rec = try JSONDecoder().decode(MBRecording.self, from: data)

        guard let releaseID = rec.releases?.first?.id else { return [] }

        return [
            ScraperCoverResult(
                source: .musicBrainz,
                coverUrl: "https://coverartarchive.org/release/\(releaseID)/front-500",
                thumbnailUrl: "https://coverartarchive.org/release/\(releaseID)/front-250"
            )
        ]
    }

    func getLyrics(externalId: String) async throws -> ScraperLyricsResult? {
        nil // MusicBrainz doesn't provide lyrics
    }

    /// Direct cover lookups share the resource budget used by artwork downloads.
    func fetchCoverData(releaseID: String) async throws -> Data? {
        try await ConfigurableScraper.downloadResource(
            from: "https://coverartarchive.org/release/\(releaseID)/front-250",
            sourceConfig: .init(id: type.rawValue, type: type, isEnabled: true, priority: 0),
            session: session
        )
    }

    func searchAlbums(title: String, artist: String?, limit: Int) async throws -> [ScraperAlbum] {
        var query = Self.literalClause(field: "release", value: title)
        if let artist, !artist.isEmpty { query += " AND " + Self.literalClause(field: "artist", value: artist) }
        var components = URLComponents(string: "https://musicbrainz.org/ws/2/release/")!
        components.queryItems = [URLQueryItem(name: "query", value: query),
                                URLQueryItem(name: "fmt", value: "json"),
                                URLQueryItem(name: "limit", value: String(min(max(limit, 1), 100)))]
        let data = try await throttledRequest(url: components.url!)
        return try JSONDecoder().decode(AlbumSearchResponse.self, from: data).releases.map { release in
            ScraperAlbum(externalID: release.id, source: .musicBrainz, title: release.title,
                         artist: release.artist, year: release.year, releaseDateTag: ArtistReleaseDate.detailTag(from: release.date),
                         trackCount: release.trackCount ?? release.media?.compactMap(\.trackCount).reduce(0, +),
                         edition: [release.country, release.disambiguation].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
        }
    }

    func albumTracks(externalID: String) async throws -> [ScraperDetail] {
        guard UUID(uuidString: externalID) != nil else { throw ScraperError.notFound }
        var components = URLComponents(string: "https://musicbrainz.org/ws/2/release/" + externalID)!
        components.queryItems = [URLQueryItem(name: "inc", value: "recordings+artist-credits"),
                                URLQueryItem(name: "fmt", value: "json")]
        let data = try await throttledRequest(url: components.url!)
        let album = try JSONDecoder().decode(AlbumRelease.self, from: data)
        return (album.media ?? []).flatMap { medium in
            (medium.tracks ?? []).map { track in
                ScraperDetail(externalId: track.id, source: .musicBrainz, title: track.title,
                              artist: Self.creditName(track.artistCredit) ?? track.recording?.primaryArtistName ?? album.artist,
                              albumArtist: album.artist, album: album.title, year: album.year, releaseDateTag: ArtistReleaseDate.detailTag(from: album.date),
                              trackNumber: track.position, discNumber: medium.position,
                              durationMs: track.length ?? track.recording?.length)
            }
        }
    }

    private static func creditName(_ credits: [AlbumArtistCredit]?) -> String? {
        let text = credits?.map { ($0.name ?? $0.artist?.name ?? "") + ($0.joinphrase ?? "") }.joined()
        return text?.isEmpty == false ? text : nil
    }

    private struct AlbumSearchResponse: Decodable { let releases: [AlbumRelease] }
    private struct AlbumArtistCredit: Decodable {
        let name: String?
        let artist: MBArtist?
        let joinphrase: String?
    }
    private struct AlbumRelease: Decodable {
        let id: String
        let title: String
        let date: String?
        let country: String?
        let disambiguation: String?
        let trackCount: Int?
        let artistCredit: [AlbumArtistCredit]?
        let media: [AlbumMedium]?
        var artist: String? { MusicBrainzScraper.creditName(artistCredit) }
        var year: Int? { date.flatMap { Int($0.prefix(4)) } }
        enum CodingKeys: String, CodingKey {
            case id, title, date, country, disambiguation, media
            case trackCount = "track-count"
            case artistCredit = "artist-credit"
        }
    }
    private struct AlbumMedium: Decodable {
        let position: Int?
        let trackCount: Int?
        let tracks: [AlbumTrack]?
        enum CodingKeys: String, CodingKey {
            case position, tracks
            case trackCount = "track-count"
        }
    }
    private struct AlbumTrack: Decodable {
        let id: String
        let title: String
        let position: Int?
        let length: Int?
        let artistCredit: [AlbumArtistCredit]?
        let recording: MBRecording?
        enum CodingKeys: String, CodingKey {
            case id, title, position, length, recording
            case artistCredit = "artist-credit"
        }
    }

    // MARK: - Rate Limiting

    private static func recordingURL(_ id: String) -> URL? {
        URL(string: "https://musicbrainz.org/ws/2/recording/\(id)?inc=artist-credits+releases+tags&fmt=json")
    }

    private func throttledRequest(url: URL, cache: ScraperResponseCache? = nil) async throws -> Data {
        if let cached = cache?.data(for: url) { return cached }
        let send: @Sendable () async throws -> (Data, URLResponse) = { [session] in
            try await ScraperResponseCache.send(url, session: session, cache: cache)
        }
        do {
            if let requestExecutor {
                return try await requestExecutor.execute(replay: .idempotent, send).data
            }
            let quota = RequestQuota.musicBrainz(for: url) ?? Self.quota
            return try await quotaRegistry.execute(for: quota, replay: .idempotent, send).data
        } catch let failure as HTTPResponseFailure where failure.statusCode == 429 || failure.statusCode == 503 {
            // Preserve the scheduler's existing deferral signal. The executor
            // independently enforces long server cooldowns across all callers.
            let seconds = failure.retryAfter.map { delay in
                delay >= Double(Int.max) ? Int.max : Int(ceil(delay))
            }
            throw ScraperError.rateLimited(retryAfter: seconds)
        } catch RequestExecutor.AdmissionError.queueFull {
            throw ScraperError.busy
        }
    }

    // MARK: - MusicBrainz Models

    private struct MBRecordingSearchResult: Codable {
        let recordings: [MBRecording]?
    }

    struct MBRecording: Codable {
        let id: String
        let title: String?
        let length: Int?  // duration in milliseconds
        let artistCredit: [ArtistCredit]?
        let releases: [MBRelease]?
        let tags: [MBTag]?

        enum CodingKeys: String, CodingKey {
            case id, title, length, releases, tags
            case artistCredit = "artist-credit"
        }

        var primaryArtistName: String? {
            artistCredit?.compactMap { $0.name ?? $0.artist?.name }.first
        }

        var releaseYear: Int? {
            guard let date = releases?.first?.date else { return nil }
            return Int(String(date.prefix(4)))
        }
    }

    struct ArtistCredit: Codable {
        let name: String?
        let artist: MBArtist?
    }

    struct MBArtist: Codable {
        let id: String
        let name: String?
        var aliases: [Alias]? = nil
        struct Alias: Codable { let name: String }
    }

    struct MBRelease: Codable {
        let id: String
        let title: String?
        let date: String?
    }

    struct MBTag: Codable {
        let name: String?
    }
}
