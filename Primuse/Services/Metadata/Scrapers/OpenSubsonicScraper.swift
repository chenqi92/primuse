import CryptoKit
import Foundation
import PrimuseKit

/// OpenSubsonic / Navidrome 元数据、封面与结构化歌词刮削器。
///
/// 经 `/rest/search3.view`（旧实现自动回退 `search2`）检索候选曲目，再按需通过
/// `getSong`、`getCoverArt`、`getLyricsBySongId?enhanced=true`（回退 `getLyrics`）补齐标签、原图与逐字/多轨歌词。
/// 封面引用采用无凭据内部协议 `opensubsonic-scraper://`，避免鉴权参数落入 URL 字符串或被 HTTP→HTTPS 误改写。
actor OpenSubsonicScraper: MusicScraper {
    static let coverScheme = "opensubsonic-scraper"
    private static let clientName = "Primuse"

    let type = MusicScraperType.openSubsonic

    private let targets: [OpenSubsonicScraperTarget]
    private let requestPool: ScraperRequestPool
    private let dataLoader: (@Sendable (URLRequest, OpenSubsonicScraperTarget) async throws -> (Data, HTTPURLResponse))?
    private var sessionsByTargetID: [String: URLSession] = [:]
    private var usesEncodedPasswordByTargetID: [String: Bool] = [:]
    private var isOpenSubsonicByTargetID: [String: Bool] = [:]
    private var serverTypeByTargetID: [String: String] = [:]
    private var didPingTargetIDs = Set<String>()
    private var coverArtIDByExternalID: [String: String] = [:]

    init(
        targets: [OpenSubsonicScraperTarget]? = nil,
        requestPool: ScraperRequestPool = .shared,
        dataLoader: (@Sendable (URLRequest, OpenSubsonicScraperTarget) async throws -> (Data, HTTPURLResponse))? = nil
    ) {
        self.targets = targets ?? OpenSubsonicScraperTargetResolver.resolveTargets()
        self.requestPool = requestPool
        self.dataLoader = dataLoader
        for target in self.targets {
            self.usesEncodedPasswordByTargetID[target.id] = target.prefersEncodedPassword
        }
    }

    deinit {
        for session in sessionsByTargetID.values {
            session.invalidateAndCancel()
        }
    }

    func isCoolingDown() async -> Bool {
        guard !targets.isEmpty else { return false }
        for target in targets {
            if await !requestPool.isCoolingDown(for: ScraperRequestPool.lyricsKey(target.baseURL.absoluteString)) {
                return false
            }
        }
        return true
    }

    // MARK: - MusicScraper

    func search(query: String, artist: String?, album: String?, limit: Int) async throws -> ScraperSearchResult {
        guard !targets.isEmpty else { return .empty(.openSubsonic) }
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return .empty(.openSubsonic) }

        let combinedQuery = Self.combinedSearchQuery(title: trimmedQuery, artist: artist)
        let perTargetLimit = max(5, min(limit * 2, 50))
        var collected: [ScraperSearchItem] = []
        var firstError: (any Error)?

        for target in targets {
            try Task.checkCancellation()
            do {
                let items = try await searchSingleTarget(
                    target,
                    query: combinedQuery,
                    fallbackTitleOnlyQuery: trimmedQuery != combinedQuery ? trimmedQuery : nil,
                    limit: perTargetLimit
                )
                collected.append(contentsOf: items)
            } catch {
                if Self.isCancellation(error) { throw error }
                if firstError == nil { firstError = error }
            }
        }

        if collected.isEmpty, let firstError {
            throw firstError
        }

        let ranked = ScraperManager.topMatches(
            in: collected,
            title: trimmedQuery,
            artist: artist,
            durationMs: nil,
            maxCount: max(1, limit),
            album: album
        )
        return ScraperSearchResult(items: ranked, source: .openSubsonic)
    }

    func getDetail(externalId: String) async throws -> ScraperDetail? {
        guard let (target, songID) = resolveExternalID(externalId) else { return nil }
        try await ensureConnected(target)
        let container: ScrapeSongContainer = try await requestJSON(
            "getSong",
            query: [URLQueryItem(name: "id", value: songID)],
            target: target
        )
        guard let child = container.song else { return nil }
        if let coverArt = child.coverArt, !coverArt.isEmpty {
            coverArtIDByExternalID[externalId] = coverArt
        }
        return makeDetail(from: child, target: target)
    }

    func getCoverArt(externalId: String) async throws -> [ScraperCoverResult] {
        guard let (target, songID) = resolveExternalID(externalId) else { return [] }
        var coverArtID = coverArtIDByExternalID[externalId]
        if coverArtID == nil {
            try await ensureConnected(target)
            let container: ScrapeSongContainer = try await requestJSON(
                "getSong",
                query: [URLQueryItem(name: "id", value: songID)],
                target: target
            )
            coverArtID = container.song?.coverArt
            if let coverArtID, !coverArtID.isEmpty {
                coverArtIDByExternalID[externalId] = coverArtID
            }
        }
        guard let coverArtID, !coverArtID.isEmpty else { return [] }
        let fullURL = Self.makeManagedCoverURL(targetID: target.id, coverArtID: coverArtID, size: 1200)
        let thumbURL = Self.makeManagedCoverURL(targetID: target.id, coverArtID: coverArtID, size: 480)
        return [ScraperCoverResult(source: .openSubsonic, coverUrl: fullURL, thumbnailUrl: thumbURL)]
    }

    func getLyrics(externalId: String) async throws -> ScraperLyricsResult? {
        guard let (target, songID) = resolveExternalID(externalId) else { return nil }
        try await ensureConnected(target)

        // 1. 优先尝试 OpenSubsonic `getLyricsBySongId`（支持逐字时间轴与多轨翻译/音译）。
        if let structured = try await fetchStructuredLyrics(songID: songID, target: target) {
            return structured
        }

        // 2. 回退经典 Subsonic `getLyrics?artist=&title=`。
        let songContainer: ScrapeSongContainer? = try? await requestJSON(
            "getSong",
            query: [URLQueryItem(name: "id", value: songID)],
            target: target
        )
        guard let child = songContainer?.song,
              let title = Self.cleaned(child.title, unknown: ""), !title.isEmpty else {
            return nil
        }
        var query = [URLQueryItem(name: "title", value: title)]
        if let artist = Self.primaryArtist(from: child) {
            query.append(URLQueryItem(name: "artist", value: artist))
        }
        let legacy: ScrapeLegacyLyricsContainer? = try? await requestJSON(
            "getLyrics",
            query: query,
            target: target
        )
        guard let raw = legacy?.lyrics?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if LyricsFormat.detect(raw) != .plain {
            return ScraperLyricsResult(source: .openSubsonic, lrcContent: raw)
        }
        return ScraperLyricsResult(source: .openSubsonic, plainText: raw)
    }

    // MARK: - Managed Cover Resource Download

    nonisolated static func isManagedCoverURL(_ urlString: String) -> Bool {
        urlString.lowercased().hasPrefix("\(coverScheme)://")
    }

    nonisolated static func makeManagedCoverURL(targetID: String, coverArtID: String, size: Int? = nil) -> String {
        var components = URLComponents()
        components.scheme = coverScheme
        components.host = "cover"
        var items = [
            URLQueryItem(name: "target", value: targetID),
            URLQueryItem(name: "id", value: coverArtID),
        ]
        if let size {
            items.append(URLQueryItem(name: "size", value: String(size)))
        }
        components.queryItems = items
        return components.string ?? "\(coverScheme)://cover"
    }

    nonisolated static func parseManagedCoverURL(_ urlString: String) -> (targetID: String, coverArtID: String, size: Int?)? {
        guard isManagedCoverURL(urlString),
              let components = URLComponents(string: urlString),
              let items = components.queryItems else { return nil }
        guard let targetID = items.first(where: { $0.name == "target" })?.value, !targetID.isEmpty,
              let coverArtID = items.first(where: { $0.name == "id" })?.value, !coverArtID.isEmpty
        else { return nil }
        let size = items.first(where: { $0.name == "size" })?.value.flatMap(Int.init)
        return (targetID, coverArtID, size)
    }

    static func downloadCoverResource(
        from urlString: String,
        targets: [OpenSubsonicScraperTarget]? = nil,
        dataLoader: (@Sendable (URLRequest, OpenSubsonicScraperTarget) async throws -> (Data, HTTPURLResponse))? = nil
    ) async throws -> Data? {
        let scraper = OpenSubsonicScraper(targets: targets, dataLoader: dataLoader)
        return try await scraper.downloadCoverData(from: urlString)
    }

    func downloadCoverData(from urlString: String) async throws -> Data? {
        guard let parsed = Self.parseManagedCoverURL(urlString),
              let target = targets.first(where: { $0.id == parsed.targetID }) else {
            return nil
        }
        try await ensureConnected(target)
        var query = [URLQueryItem(name: "id", value: parsed.coverArtID)]
        if let size = parsed.size {
            query.append(URLQueryItem(name: "size", value: String(size)))
        }
        guard let url = buildRESTURL(method: "getCoverArt", query: query, target: target) else {
            return nil
        }
        var mutableRequest = URLRequest(url: url)
        mutableRequest.timeoutInterval = 20
        let request = mutableRequest
        let executor = await requestPool.executor(for: ScraperRequestPool.lyricsKey(target.baseURL.absoluteString))
        let (data, http) = try await executor.execute { [self] in
            try await self.performData(request: request, target: target)
        }
        guard (200...299).contains(http.statusCode), !data.isEmpty else { return nil }
        // Subsonic 应用层错误有时以 HTTP 200 + JSON/XML status:"failed" 返回，避免把错误报文当图片。
        if let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
           contentType.contains("json") || contentType.contains("xml") {
            return nil
        }
        return data
    }

    // MARK: - Probe (设置页连接测试)

    enum ProbeResult: Sendable, Equatable {
        case ok(serverType: String?, isOpenSubsonic: Bool)
        case failed(String)
    }

    static func probe(
        address: String,
        username: String,
        password: String,
        dataLoader: (@Sendable (URLRequest, OpenSubsonicScraperTarget) async throws -> (Data, HTTPURLResponse))? = nil
    ) async -> ProbeResult {
        guard let baseURL = OpenSubsonicScraperSettings.normalizedBaseURL(from: address) else {
            return .failed(URLError(.badURL).localizedDescription)
        }
        let target = OpenSubsonicScraperTarget(
            id: "probe",
            displayName: baseURL.host ?? "OpenSubsonic",
            baseURL: baseURL,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            password: password,
            apiVersion: "1.16.1",
            prefersEncodedPassword: false,
            alternateTLSValidationHostname: nil
        )
        let scraper = OpenSubsonicScraper(targets: [target], dataLoader: dataLoader)
        do {
            try await scraper.ensureConnected(target)
            let serverType = await scraper.serverTypeByTargetID[target.id]
            let isOpen = await scraper.isOpenSubsonicByTargetID[target.id] ?? false
            return .ok(serverType: serverType, isOpenSubsonic: isOpen)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - Private implementation

    private func searchSingleTarget(
        _ target: OpenSubsonicScraperTarget,
        query: String,
        fallbackTitleOnlyQuery: String?,
        limit: Int
    ) async throws -> [ScraperSearchItem] {
        try await ensureConnected(target)
        var children = try await executeSearchQuery(query, limit: limit, target: target)
        if children.isEmpty, let fallbackTitleOnlyQuery {
            children = try await executeSearchQuery(fallbackTitleOnlyQuery, limit: limit, target: target)
        }
        var seen = Set<String>()
        var results: [ScraperSearchItem] = []
        for child in children {
            guard child.isVideo != true, child.isDir != true,
                  !child.id.isEmpty, seen.insert(child.id).inserted else { continue }
            let externalID = "\(target.id)|\(child.id)"
            if let coverArt = child.coverArt, !coverArt.isEmpty {
                coverArtIDByExternalID[externalID] = coverArt
            }
            results.append(makeSearchItem(from: child, externalID: externalID, target: target))
        }
        return results
    }

    private func executeSearchQuery(
        _ query: String,
        limit: Int,
        target: OpenSubsonicScraperTarget
    ) async throws -> [ScrapeChild] {
        let items = SubsonicSearch3Policy.realtimeQueryItems(
            query: query,
            songLimit: limit,
            albumLimit: SubsonicSearch3Policy.defaultRealtimeAlbumCount,
            artistLimit: 0
        )
        let isOpen = isOpenSubsonicByTargetID[target.id] ?? false
        let srvType = serverTypeByTargetID[target.id]

        let result: ScrapeSearchResult
        do {
            let container: ScrapeSearch3Container = try await requestJSON("search3", query: items, target: target)
            if let searchResult = container.searchResult3 {
                result = searchResult
            } else if SubsonicSearch3Policy.shouldFallbackToSearch2(isOpenSubsonic: isOpen, serverType: srvType) {
                let fallback: ScrapeSearch2Container = try await requestJSON("search2", query: items, target: target)
                result = fallback.searchResult2 ?? ScrapeSearchResult(album: nil, song: nil)
            } else {
                result = ScrapeSearchResult(album: nil, song: nil)
            }
        } catch let ScraperError.networkError(message) where SubsonicSearch3Policy.shouldFallbackToSearch2(
            isOpenSubsonic: isOpen,
            serverType: srvType,
            errorMessage: message
        ) {
            let fallback: ScrapeSearch2Container = try await requestJSON("search2", query: items, target: target)
            result = fallback.searchResult2 ?? ScrapeSearchResult(album: nil, song: nil)
        }

        let directSongs = (result.song?.values ?? []).filter { $0.isVideo != true && $0.isDir != true }
        if !directSongs.isEmpty {
            return directSongs
        }

        var expanded: [ScrapeChild] = []
        for album in (result.album?.values ?? []).prefix(SubsonicSearch3Policy.fallbackAlbumExpansionLimit) {
            try Task.checkCancellation()
            guard expanded.count < limit else { break }
            if let detail: ScrapeAlbumContainer = try? await requestJSON(
                "getAlbum",
                query: [URLQueryItem(name: "id", value: album.id)],
                target: target
            ) {
                expanded.append(contentsOf: (detail.album?.song?.values ?? []).prefix(limit - expanded.count))
            }
        }
        return expanded
    }

    private func fetchStructuredLyrics(
        songID: String,
        target: OpenSubsonicScraperTarget
    ) async throws -> ScraperLyricsResult? {
        let container: ScrapeLyricsContainer
        do {
            container = try await requestJSON(
                "getLyricsBySongId",
                query: [
                    URLQueryItem(name: "id", value: songID),
                    URLQueryItem(name: "enhanced", value: "true"),
                ],
                target: target
            )
        } catch {
            try Task.checkCancellation()
            guard let retry: ScrapeLyricsContainer = try? await requestJSON(
                "getLyricsBySongId",
                query: [URLQueryItem(name: "id", value: songID)],
                target: target
            ) else {
                return nil
            }
            container = retry
        }
        let tracks = container.lyricsList?.structuredLyrics?.values ?? []
        guard !tracks.isEmpty,
              let content = OpenSubsonicLyricsConverter.text(from: tracks) else {
            return nil
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if LyricsFormat.detect(trimmed) != .plain {
            return ScraperLyricsResult(source: .openSubsonic, lrcContent: trimmed)
        }
        return ScraperLyricsResult(source: .openSubsonic, plainText: trimmed)
    }

    private func ensureConnected(_ target: OpenSubsonicScraperTarget) async throws {
        guard !didPingTargetIDs.contains(target.id) else { return }
        let ping: ScrapePingContainer
        do {
            ping = try await requestJSON("ping", query: [], target: target)
        } catch SubsonicTokenFallbackError.tokenUnsupported {
            usesEncodedPasswordByTargetID[target.id] = true
            ping = try await requestJSON("ping", query: [], target: target)
        }
        isOpenSubsonicByTargetID[target.id] = ping.openSubsonic ?? false
        if let type = ping.type { serverTypeByTargetID[target.id] = type }
        didPingTargetIDs.insert(target.id)
    }

    private func requestJSON<C: ScrapeResponseContainer>(
        _ method: String,
        query: [URLQueryItem],
        target: OpenSubsonicScraperTarget
    ) async throws -> C {
        guard let url = buildRESTURL(method: method, query: query, target: target) else {
            throw ScraperError.networkError("Invalid URL for \(method)")
        }
        var mutableRequest = URLRequest(url: url)
        mutableRequest.timeoutInterval = 15
        let request = mutableRequest
        let executor = await requestPool.executor(for: ScraperRequestPool.lyricsKey(target.baseURL.absoluteString))
        let (data, http): (Data, HTTPURLResponse)
        do {
            (data, http) = try await executor.execute { [self] in
                try await self.performData(request: request, target: target)
            }
        } catch {
            throw ScraperRequestPool.scraperError(error)
        }
        if http.statusCode == 429 || http.statusCode == 503 {
            throw ScraperError.rateLimited(retryAfter: nil)
        }
        guard (200...299).contains(http.statusCode) else {
            throw ScraperError.networkError("HTTP \(http.statusCode)")
        }
        let container: C = try Self.decodeEnvelope(data)
        guard container.status == "ok" else {
            if let code = container.error?.code,
               SubsonicResponseCompatibility.shouldRetryWithEncodedPassword(
                   errorCode: code,
                   alreadyUsingEncodedPassword: usesEncodedPasswordByTargetID[target.id] == true
               ) {
                throw SubsonicTokenFallbackError.tokenUnsupported
            }
            let msg = container.error?.message ?? "Subsonic error \(container.error?.code ?? -1)"
            throw ScraperError.networkError(msg)
        }
        return container
    }

    private func performData(
        request: URLRequest,
        target: OpenSubsonicScraperTarget
    ) async throws -> (Data, HTTPURLResponse) {
        if let dataLoader {
            return try await dataLoader(request, target)
        }
        let session = session(for: target)
        let (data, response) = try await TrustedHTTPTransport.data(for: request, session: session)
        guard let http = response as? HTTPURLResponse else {
            throw ScraperError.networkError("Invalid HTTP response")
        }
        return (data, http)
    }

    private func session(for target: OpenSubsonicScraperTarget) -> URLSession {
        if let existing = sessionsByTargetID[target.id] { return existing }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 45
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpAdditionalHeaders = ["User-Agent": "Primuse/1.0"]
        let created = URLSession(
            configuration: config,
            delegate: SmartSSLDelegate(
                redirectPolicy: .sameEndpoint,
                alternateServerTrustHostname: target.alternateTLSValidationHostname,
                alternateServerTrustEndpoint: NetworkEndpointIdentity(url: target.baseURL)
            ),
            delegateQueue: nil
        )
        sessionsByTargetID[target.id] = created
        return created
    }

    private func buildRESTURL(
        method: String,
        query: [URLQueryItem],
        target: OpenSubsonicScraperTarget
    ) -> URL? {
        let url = ProxyPrefixedBasePathPolicy.appending("rest/\(method).view", to: target.baseURL)
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var auth = [URLQueryItem(name: "u", value: target.username)]
        if usesEncodedPasswordByTargetID[target.id] == true {
            let hex = target.password.utf8.map { String(format: "%02x", $0) }.joined()
            auth.append(URLQueryItem(name: "p", value: "enc:\(hex)"))
        } else {
            let salt = (0..<12).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
            let token = Insecure.MD5.hash(data: Data((target.password + salt).utf8))
                .map { String(format: "%02x", $0) }.joined()
            auth.append(URLQueryItem(name: "t", value: token))
            auth.append(URLQueryItem(name: "s", value: salt))
        }
        auth.append(URLQueryItem(name: "v", value: target.apiVersion))
        auth.append(URLQueryItem(name: "c", value: Self.clientName))
        auth.append(URLQueryItem(name: "f", value: "json"))
        components.queryItems = auth + query
        return FormSafeQueryURLBuilder.url(from: components)
    }

    private func resolveExternalID(_ externalID: String) -> (OpenSubsonicScraperTarget, String)? {
        let parts = externalID.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
              let target = targets.first(where: { $0.id == parts[0] }) else {
            return nil
        }
        return (target, parts[1])
    }

    private func makeSearchItem(
        from child: ScrapeChild,
        externalID: String,
        target: OpenSubsonicScraperTarget
    ) -> ScraperSearchItem {
        let artistAliases = (child.artists ?? []).compactMap { Self.cleaned($0.name, unknown: "[Unknown Artist]") }
        let coverURL = child.coverArt.flatMap { id in
            id.isEmpty ? nil : Self.makeManagedCoverURL(targetID: target.id, coverArtID: id, size: 480)
        }
        return ScraperSearchItem(
            externalId: externalID,
            source: .openSubsonic,
            title: Self.cleaned(child.title, unknown: "") ?? child.id,
            artist: Self.primaryArtist(from: child),
            album: Self.cleaned(child.album, unknown: "[Unknown Album]"),
            year: child.year,
            durationMs: child.duration.map { $0 * 1_000 },
            coverUrl: coverURL,
            trackNumber: child.track,
            genres: Self.resolvedGenres(from: child),
            artistAliases: artistAliases
        )
    }

    private func makeDetail(from child: ScrapeChild, target: OpenSubsonicScraperTarget) -> ScraperDetail {
        let externalID = "\(target.id)|\(child.id)"
        let albumArtistNames = (child.albumArtists ?? []).compactMap { Self.cleaned($0.name, unknown: "[Unknown Artist]") }
        let albumArtist = Self.cleaned(child.displayAlbumArtist, unknown: "[Unknown Artist]")
            ?? (albumArtistNames.isEmpty ? nil : albumArtistNames.joined(separator: "; "))
        let coverURL = child.coverArt.flatMap { id in
            id.isEmpty ? nil : Self.makeManagedCoverURL(targetID: target.id, coverArtID: id, size: 1200)
        }
        return ScraperDetail(
            externalId: externalID,
            source: .openSubsonic,
            title: Self.cleaned(child.title, unknown: "") ?? child.id,
            artist: Self.primaryArtist(from: child),
            albumArtist: albumArtist,
            album: Self.cleaned(child.album, unknown: "[Unknown Album]"),
            year: child.year,
            trackNumber: child.track,
            discNumber: child.discNumber,
            durationMs: child.duration.map { $0 * 1_000 },
            genres: Self.resolvedGenres(from: child),
            coverUrl: coverURL,
            artistAliases: (child.artists ?? []).compactMap { Self.cleaned($0.name, unknown: "[Unknown Artist]") }
        )
    }

    private static func combinedSearchQuery(title: String, artist: String?) -> String {
        guard let artist = artist?.trimmingCharacters(in: .whitespacesAndNewlines),
              !artist.isEmpty,
              !title.localizedCaseInsensitiveContains(artist) else {
            return title
        }
        return "\(title) \(artist)"
    }

    private static func primaryArtist(from child: ScrapeChild) -> String? {
        cleaned(child.displayArtist, unknown: "[Unknown Artist]")
            ?? cleaned(child.artist, unknown: "[Unknown Artist]")
            ?? (child.artists ?? []).compactMap { cleaned($0.name, unknown: "[Unknown Artist]") }.first
    }

    private static func resolvedGenres(from child: ScrapeChild) -> [String]? {
        let merged = child.genres?.genre(fallback: child.genre) ?? child.genre
        guard let merged else { return nil }
        let parts = merged
            .split(whereSeparator: { $0 == ";" || $0 == "/" || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts
    }

    private static func cleaned(_ value: String?, unknown: String) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed != unknown else { return nil }
        return trimmed
    }

    private static func decodeEnvelope<C: Decodable>(_ data: Data) throws -> C {
        let decoder = JSONDecoder()
        if let direct = try? decoder.decode(ScrapeEnvelope<C>.self, from: data) {
            return direct.subsonicResponse
        }
        let normalized = try SubsonicResponseCompatibility.normalizedJSONData(data)
        return try decoder.decode(ScrapeEnvelope<C>.self, from: normalized).subsonicResponse
    }

    private static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }
}

private enum SubsonicTokenFallbackError: Error {
    case tokenUnsupported
}

private protocol ScrapeResponseContainer: Decodable {
    var status: String { get }
    var error: ScrapeAPIError? { get }
}

private struct ScrapeEnvelope<C: Decodable>: Decodable {
    let subsonicResponse: C
    enum CodingKeys: String, CodingKey { case subsonicResponse = "subsonic-response" }
}

private struct ScrapeAPIError: Decodable {
    let code: Int
    let message: String?
}

private struct ScrapePingContainer: ScrapeResponseContainer {
    let status: String
    let error: ScrapeAPIError?
    let type: String?
    let openSubsonic: Bool?
}

private struct ScrapeSearch3Container: ScrapeResponseContainer {
    let status: String
    let error: ScrapeAPIError?
    let searchResult3: ScrapeSearchResult?
}

private struct ScrapeSearch2Container: ScrapeResponseContainer {
    let status: String
    let error: ScrapeAPIError?
    let searchResult2: ScrapeSearchResult?
}

private struct ScrapeSearchResult: Decodable, Sendable {
    let album: SubsonicLossyList<ScrapeAlbumSummary>?
    let song: SubsonicLossyList<ScrapeChild>?
}

private struct ScrapeAlbumSummary: Decodable, Sendable {
    let id: String
    enum CodingKeys: String, CodingKey { case id }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try SubsonicFlexibleValue.requiredString(c, forKey: .id)
    }
}

private struct ScrapeAlbumContainer: ScrapeResponseContainer {
    struct AlbumBody: Decodable, Sendable {
        let song: SubsonicLossyList<ScrapeChild>?
    }
    let status: String
    let error: ScrapeAPIError?
    let album: AlbumBody?
}

private struct ScrapeSongContainer: ScrapeResponseContainer {
    let status: String
    let error: ScrapeAPIError?
    let song: ScrapeChild?
}

private struct ScrapeLyricsContainer: ScrapeResponseContainer {
    struct LyricsList: Decodable {
        let structuredLyrics: SubsonicLossyList<OpenSubsonicLyricsConverter.Track>?
    }
    let status: String
    let error: ScrapeAPIError?
    let lyricsList: LyricsList?
}

private struct ScrapeLegacyLyricsContainer: ScrapeResponseContainer {
    struct LegacyText: Decodable { let value: String? }
    let status: String
    let error: ScrapeAPIError?
    let lyrics: LegacyText?
}

private struct ScrapeArtistRef: Decodable, Sendable {
    let name: String?
}

private struct ScrapeChild: Decodable, Sendable {
    let id: String
    let isDir: Bool?
    let isVideo: Bool?
    let title: String?
    let album: String?
    let artist: String?
    let displayArtist: String?
    let artists: [ScrapeArtistRef]?
    let displayAlbumArtist: String?
    let albumArtists: [ScrapeArtistRef]?
    let track: Int?
    let discNumber: Int?
    let year: Int?
    let duration: Int?
    let genre: String?
    let genres: ServerGenreList?
    let coverArt: String?

    enum CodingKeys: String, CodingKey {
        case id, isDir, isVideo, title, album, artist, displayArtist, artists
        case displayAlbumArtist, albumArtists, track, discNumber, year, duration, genre, genres, coverArt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try SubsonicFlexibleValue.requiredString(c, forKey: .id)
        isDir = SubsonicFlexibleValue.optionalBool(c, forKey: .isDir)
        isVideo = SubsonicFlexibleValue.optionalBool(c, forKey: .isVideo)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        album = try c.decodeIfPresent(String.self, forKey: .album)
        artist = try c.decodeIfPresent(String.self, forKey: .artist)
        displayArtist = try c.decodeIfPresent(String.self, forKey: .displayArtist)
        artists = try c.decodeIfPresent(SubsonicLossyList<ScrapeArtistRef>.self, forKey: .artists)?.values
        displayAlbumArtist = try c.decodeIfPresent(String.self, forKey: .displayAlbumArtist)
        albumArtists = try c.decodeIfPresent(SubsonicLossyList<ScrapeArtistRef>.self, forKey: .albumArtists)?.values
        track = SubsonicFlexibleValue.optionalInt(c, forKey: .track)
        discNumber = SubsonicFlexibleValue.optionalInt(c, forKey: .discNumber)
        year = SubsonicFlexibleValue.optionalInt(c, forKey: .year)
        duration = SubsonicFlexibleValue.optionalInt(c, forKey: .duration)
        genre = try c.decodeIfPresent(String.self, forKey: .genre)
        genres = try c.decodeIfPresent(ServerGenreList.self, forKey: .genres)
        coverArt = SubsonicFlexibleValue.optionalString(c, forKey: .coverArt)
    }
}
