import Foundation
import Observation
import PrimuseKit

/// MusicBrainz + Wikidata structured artist profile client, including the open-licensed Wikimedia Commons portrait.
/// All MusicBrainz requests go through `RequestQuotaRegistry` (`RequestQuota.Service.musicBrainz`),
/// sharing the unified 1 req/s serialized quota and HTTP 503 backoff with `MusicBrainzScraper`.
actor ArtistMetadataClient {
    static let shared = ArtistMetadataClient()

    typealias RequestLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    enum LookupError: Error, Sendable {
        case badResponse
        case unreachable
        case rateLimited(retryAfter: TimeInterval?)
    }

    private let loader: RequestLoader
    private let quotaRegistry: RequestQuotaRegistry

    init(
        loader: RequestLoader? = nil,
        quotaRegistry: RequestQuotaRegistry = .shared
    ) {
        self.quotaRegistry = quotaRegistry
        if let loader {
            self.loader = loader
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 12
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            configuration.httpAdditionalHeaders = ["User-Agent": WikipediaInsightPolicy.userAgent]
            let session = URLSession(configuration: configuration)
            self.loader = { request in
                try await session.data(for: request)
            }
        }
    }

    func fetchProfile(
        name: String,
        albums: [LibraryInsightSubject.AlbumReference],
        recordID: String,
        languageCode: String,
        knownMBID: String? = nil,
        previous: ArtistMetadataRecord? = nil,
        now: Date = Date()
    ) async throws -> ArtistMetadataRecord? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }

        let mbid: String?
        if let knownMBID, ArtistMetadataPolicy.isValidMBID(knownMBID) {
            mbid = knownMBID
        } else {
            mbid = try await resolveArtistMBID(name: trimmedName, albums: albums)
        }
        guard let mbid, let detailURL = ArtistMetadataPolicy.artistDetailURL(mbid: mbid) else {
            return nil
        }

        let detailData = try await musicBrainz(detailURL)
        guard var profile = ArtistMetadataPolicy.parseArtistProfile(
            fromDetail: detailData,
            recordID: recordID,
            fallbackName: trimmedName,
            updatedAt: now
        ) else {
            return nil
        }

        if let wikidataID = profile.wikidataID {
            await attachWikidataEntity(
                to: &profile,
                wikidataID: wikidataID,
                languageCode: languageCode,
                previous: previous?.wikidataID == wikidataID ? previous : nil
            )
        }
        return profile
    }

    /// One Wikidata entity request supplies the Wikipedia link (sitelinks) and the Commons portrait (P18).
    /// A lookup that cannot complete keeps what the previous record of the same entity had instead of erasing it.
    private func attachWikidataEntity(
        to profile: inout ArtistMetadataRecord,
        wikidataID: String,
        languageCode: String,
        previous: ArtistMetadataRecord?
    ) async {
        let entity: Data
        let fileName: String?
        do {
            guard let entityURL = ArtistCommonsPortraitPolicy.entityURL(wikidataID: wikidataID) else { return }
            entity = try await get(entityURL, maxBytes: ArtistCommonsPortraitPolicy.maxEntityResponseBytes)
            fileName = try ArtistCommonsPortraitPolicy.imageFileName(fromEntity: entity, wikidataID: wikidataID)
        } catch {
            if let link = previous?.links.first(where: { $0.kind == .wikipedia }),
               !profile.links.contains(where: { $0.kind == .wikipedia }) {
                profile.links.insert(link, at: 0)
            }
            profile.portrait = previous?.portrait
            return
        }

        if let article = WikipediaInsightPolicy.article(
               fromSitelinks: entity,
               wikidataID: wikidataID,
               languageCode: languageCode
           ),
           let wikipediaURL = ArtistMetadataPolicy.wikipediaArticleURL(for: article),
           !profile.links.contains(where: { $0.kind == .wikipedia }) {
            profile.links.insert(ArtistExternalLink(kind: .wikipedia, url: wikipediaURL), at: 0)
        }

        guard let fileName, let infoURL = ArtistCommonsPortraitPolicy.imageInfoURL(fileName: fileName) else { return }
        do {
            let info = try await get(infoURL, maxBytes: ArtistCommonsPortraitPolicy.maxImageInfoResponseBytes)
            profile.portrait = try ArtistCommonsPortraitPolicy.portrait(fromImageInfo: info, fileName: fileName)
        } catch {
            if let kept = previous?.portrait, kept.fileTitle == "File:" + fileName {
                profile.portrait = kept
            }
        }
    }

    private func resolveArtistMBID(
        name: String,
        albums: [LibraryInsightSubject.AlbumReference]
    ) async throws -> String? {
        guard let searchURL = WikipediaInsightPolicy.artistSearchURL(name: name) else { return nil }
        let searchData = try await musicBrainz(searchURL)
        let candidates = ArtistMetadataPolicy.artistCandidates(fromSearch: searchData)
        let matches = ArtistMetadataPolicy.matchingArtistIDs(name: name, in: candidates)
        if matches.count == 1 { return matches[0] }
        guard matches.count > 1 else { return nil }

        let albumTitles = ArtistMetadataPolicy.representativeAlbumTitles(from: albums)
        guard !albumTitles.isEmpty else { return nil }
        let allowed = Set(matches)
        var confirmedByAlbum: [Set<String>] = []
        var bestCount = 0
        for albumTitle in albumTitles {
            try Task.checkCancellation()
            guard let releaseGroupURL = WikipediaInsightPolicy.releaseGroupSearchURL(
                title: albumTitle, artist: name
            ) else { continue }
            let data = try await musicBrainz(releaseGroupURL)
            let confirmed = ArtistMetadataPolicy.releaseGroupArtistIDs(
                fromSearch: data,
                matchingAlbumTitle: albumTitle,
                artistName: name
            ).intersection(allowed)
            confirmedByAlbum.append(confirmed)
            if confirmed.count == 1 {
                bestCount += 1
                if bestCount >= 2 { break }
            }
        }
        return ArtistMetadataPolicy.disambiguatedArtistID(
            candidateIDs: matches,
            confirmedIDsByAlbum: confirmedByAlbum
        )
    }

    private static let unreachableCodes: Set<URLError.Code> = [
        .timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
        .networkConnectionLost, .secureConnectionFailed, .notConnectedToInternet, .dataNotAllowed,
    ]

    private func musicBrainz(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let immutableRequest = request
        let loader = self.loader
        let quota = RequestQuota.musicBrainz(for: url)
            ?? RequestQuota(service: .musicBrainz, url: url)!
        do {
            return try await quotaRegistry.execute(for: quota, replay: .idempotent) {
                try await loader(immutableRequest)
            }.data
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as HTTPResponseFailure where failure.statusCode == 429 || failure.statusCode == 503 {
            throw LookupError.rateLimited(retryAfter: failure.retryAfter)
        } catch RequestExecutor.AdmissionError.queueFull {
            throw LookupError.rateLimited(retryAfter: nil)
        } catch let error as URLError where Self.unreachableCodes.contains(error.code) {
            throw LookupError.unreachable
        } catch {
            throw LookupError.badResponse
        }
    }

    /// Wikimedia API read: the final response must come from the requested host and stay within `maxBytes`.
    private func get(_ url: URL, maxBytes: Int) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await loader(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where Self.unreachableCodes.contains(error.code) {
            throw LookupError.unreachable
        }
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let host = url.host?.lowercased(), http.url?.host?.lowercased() == host,
              data.count <= maxBytes else {
            throw LookupError.badResponse
        }
        return data
    }
}

/// 歌手结构化档案（MusicBrainz 类型 / 出身地 / 年代 / 乐队成员 / 外链 + Wikidata 维基百科链接）的本地有界缓存与按需拉取。
@MainActor
@Observable
final class ArtistMetadataStore {
    private(set) var recordsByID: [String: ArtistMetadataRecord] = [:]
    private(set) var loadingIDs: Set<String> = []
    private(set) var failures: [String: String] = [:]
    private(set) var notFoundIDs: Set<String> = []
    private(set) var hasLoadedDiskCache: Bool

    @ObservationIgnored private var recency: [String] = []
    @ObservationIgnored private var failureRecency: [String] = []
    @ObservationIgnored private var notFoundRecency: [String] = []
    @ObservationIgnored private var retryAfterByID: [String: Date] = [:]
    @ObservationIgnored private var retryAfterRecency: [String] = []
    @ObservationIgnored private var inFlight: [String: Task<ArtistMetadataRecord?, Never>] = [:]
    @ObservationIgnored private var inFlightWaiters: [String: Set<UUID>] = [:]
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var persistTask: Task<Void, Never>?

    @ObservationIgnored private let storageURL: URL?
    @ObservationIgnored private let client: ArtistMetadataClient
    @ObservationIgnored private let maxCachedRecords: Int
    @ObservationIgnored private let maxDiagnosticEntries: Int
    @ObservationIgnored private let fetchGateProvider: @MainActor () -> ArtistProfileFetchGate
    @ObservationIgnored private let diskLoader: @Sendable (URL) async -> [ArtistMetadataRecord]
    @ObservationIgnored private let nowProvider: @Sendable () -> Date
    @ObservationIgnored private let persistDebounce: Duration
    @ObservationIgnored private let portraitLoader: ArtistCommonsPortraitLoader

    init(
        storageURL: URL? = ArtistMetadataStore.defaultStorageURL(),
        client: ArtistMetadataClient = .shared,
        maxCachedRecords: Int = ArtistMetadataStore.defaultMaxCachedRecords,
        maxDiagnosticEntries: Int = ArtistMetadataStore.defaultMaxDiagnosticEntries,
        fetchGateProvider: (@MainActor () -> ArtistProfileFetchGate)? = nil,
        diskLoader: (@Sendable (URL) async -> [ArtistMetadataRecord])? = nil,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        persistDebounce: Duration = .milliseconds(500),
        portraitLoader: ArtistCommonsPortraitLoader = .shared
    ) {
        self.storageURL = storageURL
        self.portraitLoader = portraitLoader
        self.client = client
        self.maxCachedRecords = max(1, maxCachedRecords)
        self.maxDiagnosticEntries = max(1, maxDiagnosticEntries)
        self.fetchGateProvider = fetchGateProvider ?? ArtistMetadataStore.defaultFetchGate
        self.diskLoader = diskLoader ?? ArtistMetadataStore.readRecordsFromDisk
        self.nowProvider = nowProvider
        self.persistDebounce = persistDebounce
        self.hasLoadedDiskCache = (storageURL == nil)
    }
}

extension ArtistMetadataStore {
    static let shared = ArtistMetadataStore()
    static let defaultMaxCachedRecords = 500
    static let defaultMaxDiagnosticEntries = 256
    static let refreshInterval: TimeInterval = 30 * 86_400
    static let notFoundCooldown: TimeInterval = 6 * 3_600
    static let transientFailureCooldown: TimeInterval = 15 * 60
    static let maxRateLimitCooldown: TimeInterval = 6 * 3_600

    static func defaultStorageURL() -> URL {
        FileManager.default
            .primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("Primuse", isDirectory: true)
            .appendingPathComponent("artist-metadata.json")
    }

    static func isEligibleArtist(_ artistName: String) -> Bool {
        let subject = LibraryInsightSubject.artist(name: artistName, genres: [], albums: [], tracks: [])
        return LibraryInsightStore.isIntroducible(subject) && !PlaceholderArtistPolicy.isPlaceholder(artistName)
    }

    static func defaultFetchGate() -> ArtistProfileFetchGate {
        #if os(tvOS)
        return ArtistMetadataPolicy.fetchGate(
            isFeatureEnabled: ScraperSettings.load().artistProfilesEnabled,
            isOfflineMode: false,
            isNetworkUnavailable: NetworkPathState.isUnavailable
        )
        #else
        let isEnabled = AppServices.shared.scraperSettingsStore.artistProfilesEnabled
        let isOffline = OfflineModeState.decode(
            UserDefaults.standard.data(forKey: OfflineModeState.storageKey)
        ).isGlobalOffline
        return ArtistMetadataPolicy.fetchGate(
            isFeatureEnabled: isEnabled,
            isOfflineMode: isOffline,
            isNetworkUnavailable: !NetworkMonitor.shared.allowsAutomaticInternetRequests
                || NetworkPathState.isUnavailable
        )
        #endif
    }

    var retryAfterCount: Int { retryAfterByID.count }

    func recordID(forArtistName name: String) -> String {
        LibraryInsightSubject.artist(name: name, genres: [], albums: [], tracks: [])
            .recordID(unknownArtistName: String(localized: "unknown_artist"))
    }

    func record(forArtistName name: String) -> ArtistMetadataRecord? {
        recordsByID[recordID(forArtistName: name)]
    }

    func isLoading(artistName: String) -> Bool {
        loadingIDs.contains(recordID(forArtistName: artistName))
    }

    func failure(forArtistName name: String) -> String? {
        failures[recordID(forArtistName: name)]
    }

    func hasNotFoundResult(forArtistName name: String) -> Bool {
        notFoundIDs.contains(recordID(forArtistName: name))
    }

    /// Loads the persisted disk cache off `@MainActor` once and merges without clobbering newer in-memory records.
    func ensureLoaded() async {
        if hasLoadedDiskCache { return }
        if let loadTask {
            await loadTask.value
            return
        }
        guard let storageURL else {
            hasLoadedDiskCache = true
            return
        }
        let diskLoader = self.diskLoader
        let task = Task<Void, Never> { @MainActor [weak self] in
            let loaded = await diskLoader(storageURL)
            guard let self else { return }
            self.mergeLoadedRecords(loaded)
            self.hasLoadedDiskCache = true
            self.loadTask = nil
        }
        loadTask = task
        await task.value
    }

    func save(_ record: ArtistMetadataRecord) {
        recordsByID[record.id] = record
        setFailure(nil, for: record.id)
        setRetryAfter(nil, for: record.id)
        setNotFound(false, for: record.id)
        touch(record.id)
        schedulePersist()
    }

    /// On-demand profile fetch. Never invoked passively on page open.
    @discardableResult
    func fetchProfile(
        artistName: String,
        albums: [LibraryInsightSubject.AlbumReference],
        forceRefresh: Bool = false,
        gate: ArtistProfileFetchGate? = nil
    ) async -> Bool {
        guard Self.isEligibleArtist(artistName) else { return false }
        await ensureLoaded()
        let id = recordID(forArtistName: artistName)
        let effectiveGate = gate ?? fetchGateProvider()
        switch effectiveGate {
        case .blocked(.disabled):
            return false
        case .blocked(.offlineMode):
            setFailure(String(localized: "artist_profile_offline_blocked"), for: id)
            return false
        case .blocked(.networkUnavailable):
            setFailure(String(localized: "artist_profile_network_unavailable"), for: id)
            return false
        case .allowed:
            break
        }

        let now = nowProvider()
        if !forceRefresh {
            if let existing = recordsByID[id] {
                touch(id)
                if now.timeIntervalSince(existing.updatedAt) < Self.refreshInterval {
                    return true
                }
            }
            if let retryAfter = retryAfterByID[id], retryAfter > now {
                return false
            }
        } else {
            setRetryAfter(nil, for: id)
            setFailure(nil, for: id)
            setNotFound(false, for: id)
        }

        let record = await performFetch(
            id: id,
            artistName: artistName,
            albums: albums,
            forceRefresh: forceRefresh
        )
        return record != nil
    }

    private func performFetch(
        id: String,
        artistName: String,
        albums: [LibraryInsightSubject.AlbumReference],
        forceRefresh: Bool
    ) async -> ArtistMetadataRecord? {
        let task: Task<ArtistMetadataRecord?, Never>
        if let existingTask = inFlight[id] {
            task = existingTask
        } else {
            let knownMBID = forceRefresh ? nil : recordsByID[id]?.musicBrainzID
            let previous = recordsByID[id]
            let portraitLoader = self.portraitLoader
            let client = self.client
            let languageCode = LibraryInsightStore.languageCode
            let nowProvider = self.nowProvider
            loadingIDs.insert(id)
            let created = Task<ArtistMetadataRecord?, Never> { [weak self] in
                defer {
                    self?.loadingIDs.remove(id)
                    self?.inFlight[id] = nil
                    self?.inFlightWaiters[id] = nil
                }
                do {
                    let mbProfile = try? await client.fetchProfile(
                        name: artistName,
                        albums: albums,
                        recordID: id,
                        languageCode: languageCode,
                        knownMBID: knownMBID,
                        previous: previous,
                        now: nowProvider()
                    )
                    try Task.checkCancellation()
                    let customResult = await CustomArtistScraperRunner.fetchMerged(
                        artistName: artistName,
                        mbid: mbProfile?.musicBrainzID ?? knownMBID,
                        album: albums.first?.title,
                        languageCode: languageCode
                    )
                    try Task.checkCancellation()
                    let effectiveMBID = mbProfile?.musicBrainzID ?? customResult?.musicBrainzID ?? knownMBID
                    let assetResult = await ArtistFanartAssetLoader.shared.fetchAndCache(
                        artistKey: artistName,
                        artistName: artistName,
                        mbid: effectiveMBID,
                        album: albums.first?.title,
                        languageCode: languageCode,
                        customResult: customResult
                    )
                    try Task.checkCancellation()
                    guard let self else { return mbProfile }
                    let mergedProfile = Self.merging(
                        profile: mbProfile,
                        custom: customResult,
                        recordID: id,
                        artistName: artistName,
                        now: nowProvider()
                    )
                    guard let profile = mergedProfile else {
                        if assetResult.portraitSource == nil && !assetResult.hasWordmark {
                            self.setRetryAfter(nowProvider().addingTimeInterval(Self.notFoundCooldown), for: id)
                            self.setNotFound(true, for: id)
                            self.setFailure(nil, for: id)
                        }
                        return nil
                    }
                    // Cache the image before the record appears so the page shows portrait and credit together;
                    // a failed download keeps the metadata and only leaves the portrait hidden.
                    if let portrait = profile.portrait, assetResult.portraitSource == nil {
                        await portraitLoader.prefetch(portrait)
                        try Task.checkCancellation()
                    }
                    if assetResult.portraitSource != nil || assetResult.hasWordmark {
                        NotificationCenter.default.post(name: .primuseArtworkDidCache, object: nil, userInfo: ["artistID": id])
                    }
                    self.save(profile)
                    return profile
                } catch is CancellationError {
                    return nil
                } catch ArtistMetadataClient.LookupError.rateLimited(let retryAfter) {
                    guard let self, !Task.isCancelled else { return nil }
                    let delay = min(max(retryAfter ?? Self.transientFailureCooldown, 5), Self.maxRateLimitCooldown)
                    self.setRetryAfter(nowProvider().addingTimeInterval(delay), for: id)
                    self.setFailure(String(localized: "artist_profile_rate_limited"), for: id)
                    return nil
                } catch ArtistMetadataClient.LookupError.unreachable {
                    guard let self, !Task.isCancelled else { return nil }
                    self.setRetryAfter(nowProvider().addingTimeInterval(Self.transientFailureCooldown), for: id)
                    self.setFailure(String(localized: "artist_profile_unreachable"), for: id)
                    return nil
                } catch {
                    guard let self, !Task.isCancelled else { return nil }
                    self.setRetryAfter(nowProvider().addingTimeInterval(Self.transientFailureCooldown), for: id)
                    self.setFailure(String(localized: "artist_profile_fetch_failed"), for: id)
                    return nil
                }
            }
            inFlight[id] = created
            task = created
        }

        let waiterID = UUID()
        inFlightWaiters[id, default: []].insert(waiterID)
        return await withTaskCancellationHandler {
            let result = await task.value
            inFlightWaiters[id]?.remove(waiterID)
            if inFlightWaiters[id]?.isEmpty == true {
                inFlightWaiters[id] = nil
            }
            return result
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(waiterID, for: id)
            }
        }
    }

    private static func merging(
        profile: ArtistMetadataRecord?,
        custom: ArtistCustomScrapeResult?,
        recordID: String,
        artistName: String,
        now: Date
    ) -> ArtistMetadataRecord? {
        if var merged = profile {
            if let custom {
                if merged.musicBrainzID == nil { merged.musicBrainzID = custom.musicBrainzID }
                if merged.entityType == nil { merged.entityType = custom.entityType }
                if merged.origin == nil { merged.origin = custom.origin }
                if merged.countryCode == nil { merged.countryCode = custom.countryCode }
                if merged.lifeSpan == nil { merged.lifeSpan = custom.lifeSpan }
                if merged.disambiguation == nil { merged.disambiguation = custom.biography }
                if !custom.aliases.isEmpty {
                    let existing = Set(merged.aliases.map { $0.lowercased() })
                    merged.aliases.append(contentsOf: custom.aliases.filter { !existing.contains($0.lowercased()) })
                }
            }
            return merged
        }
        guard let custom, !custom.isEmpty else { return nil }
        return ArtistMetadataRecord(
            id: recordID,
            artistName: custom.artistName ?? artistName,
            musicBrainzID: custom.musicBrainzID,
            entityType: custom.entityType,
            origin: custom.origin,
            countryCode: custom.countryCode,
            lifeSpan: custom.lifeSpan,
            disambiguation: custom.biography,
            aliases: custom.aliases,
            updatedAt: now
        )
    }

    private func cancelWaiter(_ waiterID: UUID, for id: String) {
        inFlightWaiters[id]?.remove(waiterID)
        if inFlightWaiters[id]?.isEmpty ?? true {
            inFlightWaiters[id] = nil
            inFlight[id]?.cancel()
        }
    }

    private func touch(_ id: String) {
        recency.removeAll { $0 == id }
        recency.append(id)
        while recency.count > maxCachedRecords {
            let evicted = recency.removeFirst()
            recordsByID[evicted] = nil
        }
    }

    private func setFailure(_ message: String?, for id: String) {
        failureRecency.removeAll { $0 == id }
        guard let message else {
            failures[id] = nil
            return
        }
        failures[id] = message
        failureRecency.append(id)
        while failureRecency.count > maxDiagnosticEntries {
            let evicted = failureRecency.removeFirst()
            failures[evicted] = nil
        }
    }

    private func setRetryAfter(_ date: Date?, for id: String) {
        let now = nowProvider()
        if !retryAfterByID.isEmpty {
            let expired = retryAfterRecency.filter { key in
                guard let deadline = retryAfterByID[key] else { return true }
                return deadline.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate
            }
            for key in expired {
                retryAfterByID[key] = nil
            }
            if !expired.isEmpty {
                let expiredSet = Set(expired)
                retryAfterRecency.removeAll { expiredSet.contains($0) }
            }
        }

        retryAfterRecency.removeAll { $0 == id }
        guard let date, date > now else {
            retryAfterByID[id] = nil
            return
        }
        retryAfterByID[id] = date
        retryAfterRecency.append(id)
        while retryAfterRecency.count > maxDiagnosticEntries {
            let evicted = retryAfterRecency.removeFirst()
            retryAfterByID[evicted] = nil
        }
    }

    private func setNotFound(_ isNotFound: Bool, for id: String) {
        notFoundRecency.removeAll { $0 == id }
        guard isNotFound else {
            notFoundIDs.remove(id)
            return
        }
        notFoundIDs.insert(id)
        notFoundRecency.append(id)
        while notFoundRecency.count > maxDiagnosticEntries {
            let evicted = notFoundRecency.removeFirst()
            notFoundIDs.remove(evicted)
        }
    }

    private func mergeLoadedRecords(_ loaded: [ArtistMetadataRecord]) {
        guard !loaded.isEmpty else { return }
        let bounded = loaded
            .sorted { $0.updatedAt < $1.updatedAt }
            .suffix(maxCachedRecords)
        let existingOrder = recency
        var mergedRecency: [String] = []
        for record in bounded where recordsByID[record.id] == nil {
            recordsByID[record.id] = record
            mergedRecency.append(record.id)
        }
        mergedRecency.append(contentsOf: existingOrder)
        while mergedRecency.count > maxCachedRecords {
            let evicted = mergedRecency.removeFirst()
            recordsByID[evicted] = nil
        }
        recency = mergedRecency
    }

    nonisolated static func readRecordsFromDisk(at storageURL: URL) async -> [ArtistMetadataRecord] {
        await Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: storageURL),
                  let records = try? JSONDecoder.artistMetadata.decode([ArtistMetadataRecord].self, from: data) else {
                return []
            }
            return records
        }.value
    }

    func waitForPersistence() async {
        if let persistTask {
            await persistTask.value
        }
    }

    private func schedulePersist() {
        guard let storageURL else { return }
        let debounce = persistDebounce
        persistTask?.cancel()
        persistTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.ensureLoaded()
            if debounce > .zero {
                try? await Task.sleep(for: debounce)
            }
            guard !Task.isCancelled else { return }
            let snapshot = Array(self.recordsByID.values)
            await Task.detached(priority: .utility) {
                guard !Task.isCancelled else { return }
                do {
                    try FileManager.default.createDirectory(
                        at: storageURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    let data = try JSONEncoder.artistMetadata.encode(snapshot)
                    try data.write(to: storageURL, options: .atomic)
                } catch {
                    // Best-effort cache write; retried on next mutation.
                }
            }.value
        }
    }
}

private extension JSONEncoder {
    static let artistMetadata: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
}

private extension JSONDecoder {
    static let artistMetadata: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
