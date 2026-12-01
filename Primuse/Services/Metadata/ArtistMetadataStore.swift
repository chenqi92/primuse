import Foundation
import Observation
import PrimuseKit

/// 歌手结构化档案（MusicBrainz 类型/出身地/年代/乐队成员/外链 + Wikimedia Commons 肖像署名）的本地有界缓存与按需拉取。
@MainActor
@Observable
final class ArtistMetadataStore {
    private(set) var recordsByID: [String: ArtistMetadataRecord] = [:]
    private(set) var loadingIDs: Set<String> = []
    private(set) var failures: [String: String] = [:]

    @ObservationIgnored private var recency: [String] = []
    @ObservationIgnored private var inFlight: [String: Task<ArtistMetadataRecord?, Never>] = [:]
    @ObservationIgnored private var retryAfterByID: [String: Date] = [:]
    @ObservationIgnored private let storageURL: URL?
    @ObservationIgnored private let client: WikipediaInsightClient
    @ObservationIgnored private let portraitFetcher: @Sendable (ArtistPortraitAttribution, String, Bool) async -> Data?
    @ObservationIgnored private let fanartClient: FanartTvClient
    @ObservationIgnored private let fanartCredentialsProvider: @MainActor () -> FanartTvCredentials?
    @ObservationIgnored private let fanartShowsLogoProvider: @MainActor () -> Bool
    @ObservationIgnored private let fanartPortraitFetcher: @Sendable (FanartTvArtistArtwork, String, Bool) async -> Data?
    @ObservationIgnored private let fanartLogoFetcher: @Sendable (FanartTvArtistArtwork, String, Bool) async -> Data?
    @ObservationIgnored private let customArtistCoordinator: CustomArtistScraperCoordinator
    @ObservationIgnored private let customPortraitFetcher: @Sendable (URL, ScraperSourceConfig, String, Bool) async -> Data?
    @ObservationIgnored private let customLogoFetcher: @Sendable (URL, ScraperSourceConfig, String, Bool) async -> Data?
    @ObservationIgnored private var customEnrichedRevisionByID: [String: String] = [:]
    @ObservationIgnored private var persistTask: Task<Void, Never>?

    init(
        storageURL: URL? = ArtistMetadataStore.defaultStorageURL(),
        client: WikipediaInsightClient = .shared,
        portraitFetcher: @escaping @Sendable (ArtistPortraitAttribution, String, Bool) async -> Data? = {
            await ArtworkFetchService.shared.fetchWikimediaArtistPortrait(
                attribution: $0, artistID: $1, forceRefresh: $2
            )
        },
        fanartClient: FanartTvClient = .shared,
        fanartCredentialsProvider: @escaping @MainActor () -> FanartTvCredentials? = {
            FanartTvSettingsStore.shared.isActive ? FanartTvSettingsStore.shared.currentCredentials() : nil
        },
        fanartShowsLogoProvider: @escaping @MainActor () -> Bool = {
            FanartTvSettingsStore.shared.isActive && FanartTvSettingsStore.shared.showsWordmarkLogo
        },
        fanartPortraitFetcher: @escaping @Sendable (FanartTvArtistArtwork, String, Bool) async -> Data? = {
            await ArtworkFetchService.shared.fetchFanartArtistPortrait(
                artwork: $0, artistID: $1, forceRefresh: $2
            )
        },
        fanartLogoFetcher: @escaping @Sendable (FanartTvArtistArtwork, String, Bool) async -> Data? = {
            await ArtworkFetchService.shared.fetchFanartArtistLogo(
                artwork: $0, artistID: $1, forceRefresh: $2
            )
        },
        customArtistCoordinator: CustomArtistScraperCoordinator = .shared,
        customPortraitFetcher: @escaping @Sendable (URL, ScraperSourceConfig, String, Bool) async -> Data? = {
            await ArtworkFetchService.shared.fetchCustomScraperArtistPortrait(
                url: $0, sourceConfig: $1, artistID: $2, forceRefresh: $3
            )
        },
        customLogoFetcher: @escaping @Sendable (URL, ScraperSourceConfig, String, Bool) async -> Data? = {
            await ArtworkFetchService.shared.fetchCustomScraperArtistLogo(
                url: $0, sourceConfig: $1, artistID: $2, forceRefresh: $3
            )
        }
    ) {
        self.storageURL = storageURL
        self.client = client
        self.portraitFetcher = portraitFetcher
        self.fanartClient = fanartClient
        self.fanartCredentialsProvider = fanartCredentialsProvider
        self.fanartShowsLogoProvider = fanartShowsLogoProvider
        self.fanartPortraitFetcher = fanartPortraitFetcher
        self.fanartLogoFetcher = fanartLogoFetcher
        self.customArtistCoordinator = customArtistCoordinator
        self.customPortraitFetcher = customPortraitFetcher
        self.customLogoFetcher = customLogoFetcher
        loadFromDisk()
    }
}

extension ArtistMetadataStore {
    static let shared = ArtistMetadataStore()
    static let maxCachedRecords = 500
    static let refreshInterval: TimeInterval = 30 * 86_400
    static let notFoundCooldown: TimeInterval = 6 * 3_600
    static let transientFailureCooldown: TimeInterval = 15 * 60

    static func defaultStorageURL() -> URL {
        FileManager.default
            .primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("Primuse", isDirectory: true)
            .appendingPathComponent("artist-metadata.json")
    }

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

    func save(_ record: ArtistMetadataRecord) {
        recordsByID[record.id] = record
        failures[record.id] = nil
        retryAfterByID[record.id] = nil
        touch(record.id)
        schedulePersist()
    }

    func loadIfNeeded(
        artistID: String,
        artistName: String,
        albums: [LibraryInsightSubject.AlbumReference],
        allowNetwork: Bool,
        fetchPortraitIfEligible: Bool
    ) async {
        let subject = LibraryInsightSubject.artist(name: artistName, genres: [], albums: albums, tracks: [])
        guard LibraryInsightStore.isIntroducible(subject),
              !PlaceholderArtistPolicy.isPlaceholder(artistName) else { return }
        let id = recordID(forArtistName: artistName)
        if let existing = recordsByID[id] {
            touch(id)
            if allowNetwork {
                let (afterCustom, customPortraitReady) = await enrichWithCustomScrapers(
                    record: existing,
                    id: id,
                    artistID: artistID,
                    artistName: artistName,
                    albums: albums,
                    forceRefresh: false,
                    fetchPortrait: fetchPortraitIfEligible
                )
                let current = afterCustom ?? existing
                let (_, fanartPortraitReady) = await enrichWithFanart(
                    record: current,
                    artistID: artistID,
                    forceRefresh: false,
                    fetchPortrait: fetchPortraitIfEligible && !customPortraitReady
                )
                if fetchPortraitIfEligible, !customPortraitReady, !fanartPortraitReady,
                   let portrait = current.portrait {
                    _ = await portraitFetcher(portrait, artistID, false)
                }
            }
            let age = Date().timeIntervalSince(existing.updatedAt)
            if age < Self.refreshInterval { return }
        }
        guard allowNetwork else { return }
        if let retryAfter = retryAfterByID[id], retryAfter > Date() { return }
        _ = await performFetch(
            id: id,
            artistID: artistID,
            artistName: artistName,
            albums: albums,
            forceRefresh: false,
            fetchPortrait: fetchPortraitIfEligible
        )
    }

    @discardableResult
    func refresh(
        artistID: String,
        artistName: String,
        albums: [LibraryInsightSubject.AlbumReference],
        fetchPortrait: Bool
    ) async -> Bool {
        let subject = LibraryInsightSubject.artist(name: artistName, genres: [], albums: albums, tracks: [])
        guard LibraryInsightStore.isIntroducible(subject),
              !PlaceholderArtistPolicy.isPlaceholder(artistName) else { return false }
        let id = recordID(forArtistName: artistName)
        retryAfterByID[id] = nil
        failures[id] = nil
        let record = await performFetch(
            id: id,
            artistID: artistID,
            artistName: artistName,
            albums: albums,
            forceRefresh: true,
            fetchPortrait: fetchPortrait
        )
        return record != nil
    }

    @discardableResult
    func fetchPortrait(
        artistID: String,
        artistName: String,
        albums: [LibraryInsightSubject.AlbumReference]
    ) async -> Bool {
        let subject = LibraryInsightSubject.artist(name: artistName, genres: [], albums: albums, tracks: [])
        guard LibraryInsightStore.isIntroducible(subject),
              !PlaceholderArtistPolicy.isPlaceholder(artistName) else { return false }
        let id = recordID(forArtistName: artistName)
        if let existingPortrait = recordsByID[id]?.portrait,
           await portraitFetcher(existingPortrait, artistID, true) != nil {
            return true
        }
        let fetched = await performFetch(
            id: id,
            artistID: artistID,
            artistName: artistName,
            albums: albums,
            forceRefresh: true,
            fetchPortrait: true
        )
        guard let portrait = fetched?.portrait else { return false }
        return await portraitFetcher(portrait, artistID, true) != nil
    }

    @discardableResult
    func fetchFanartPortrait(
        artistID: String,
        artistName: String,
        albums: [LibraryInsightSubject.AlbumReference]
    ) async -> Bool {
        let subject = LibraryInsightSubject.artist(name: artistName, genres: [], albums: albums, tracks: [])
        guard LibraryInsightStore.isIntroducible(subject),
              !PlaceholderArtistPolicy.isPlaceholder(artistName),
              let credentials = fanartCredentialsProvider() else { return false }
        let id = recordID(forArtistName: artistName)
        if recordsByID[id]?.musicBrainzID == nil {
            _ = await performFetch(
                id: id,
                artistID: artistID,
                artistName: artistName,
                albums: albums,
                forceRefresh: true,
                fetchPortrait: false
            )
        }
        guard var record = recordsByID[id],
              let mbid = record.musicBrainzID,
              ArtistMetadataPolicy.isValidMBID(mbid) else { return false }
        guard let artwork = try? await fanartClient.fetchArtistArtwork(
            mbid: mbid,
            credentials: credentials,
            languageCode: LibraryInsightStore.languageCode,
            bypassCooldown: true
        ) else { return false }
        record.fanart = artwork
        save(record)
        if fanartShowsLogoProvider(), artwork.logoURL != nil {
            _ = await fanartLogoFetcher(artwork, artistID, true)
        }
        guard artwork.thumbURL != nil else { return false }
        return await fanartPortraitFetcher(artwork, artistID, true) != nil
    }

    @discardableResult
    func fetchCustomScraperPortrait(
        artistID: String,
        artistName: String,
        albums: [LibraryInsightSubject.AlbumReference]
    ) async -> Bool {
        let subject = LibraryInsightSubject.artist(name: artistName, genres: [], albums: albums, tracks: [])
        guard LibraryInsightStore.isIntroducible(subject),
              !PlaceholderArtistPolicy.isPlaceholder(artistName) else { return false }
        let id = recordID(forArtistName: artistName)
        let (_, ready) = await enrichWithCustomScrapers(
            record: recordsByID[id],
            id: id,
            artistID: artistID,
            artistName: artistName,
            albums: albums,
            forceRefresh: true,
            fetchPortrait: true
        )
        return ready
    }

    @discardableResult
    func enrichConfiguredArtworkSources(
        artistID: String,
        artistName: String,
        albums: [LibraryInsightSubject.AlbumReference],
        fetchPortrait: Bool
    ) async -> Bool {
        let id = recordID(forArtistName: artistName)
        let (afterCustom, customReady) = await enrichWithCustomScrapers(
            record: recordsByID[id],
            id: id,
            artistID: artistID,
            artistName: artistName,
            albums: albums,
            forceRefresh: false,
            fetchPortrait: fetchPortrait
        )
        if customReady { return true }
        guard let existing = afterCustom ?? recordsByID[id] else { return false }
        let (_, fanartReady) = await enrichWithFanart(
            record: existing,
            artistID: artistID,
            forceRefresh: false,
            fetchPortrait: fetchPortrait
        )
        return fanartReady
    }

    private func customArtistSourcesFingerprint() -> String {
        ScraperSettings.load().enabledArtistSources
            .map { "\($0.type.rawValue):\($0.priority)" }
            .joined(separator: "|")
    }

    private func enrichWithCustomScrapers(
        record: ArtistMetadataRecord?,
        id: String,
        artistID: String,
        artistName: String,
        albums: [LibraryInsightSubject.AlbumReference],
        forceRefresh: Bool,
        fetchPortrait: Bool
    ) async -> (ArtistMetadataRecord?, Bool) {
        let fingerprint = customArtistSourcesFingerprint()
        if !forceRefresh,
           !fingerprint.isEmpty,
           customEnrichedRevisionByID[id] == fingerprint,
           record != nil {
            return (record, false)
        }
        let output = await customArtistCoordinator.fetchArtist(
            name: artistName,
            mbid: record?.musicBrainzID,
            albums: albums,
            languageCode: LibraryInsightStore.languageCode
        )
        if !fingerprint.isEmpty {
            customEnrichedRevisionByID[id] = fingerprint
        }
        guard !output.isEmpty else { return (record, false) }

        var updated = record
        if let customResult = output.result {
            let merged = CustomArtistScrapePolicy.merging(
                base: record,
                custom: customResult,
                recordID: id,
                artistName: artistName
            )
            save(merged)
            updated = merged
        }
        if let logoURL = output.logoURL, let logoSource = output.logoSource {
            _ = await customLogoFetcher(logoURL, logoSource, artistID, forceRefresh)
        }
        if fetchPortrait, let portraitURL = output.portraitURL, let portraitSource = output.portraitSource {
            let data = await customPortraitFetcher(portraitURL, portraitSource, artistID, forceRefresh)
            return (updated, data != nil)
        }
        return (updated, false)
    }

    @discardableResult
    func enrichFanartIfConfigured(
        artistID: String,
        artistName: String,
        fetchPortrait: Bool
    ) async -> Bool {
        let id = recordID(forArtistName: artistName)
        guard let existing = recordsByID[id] else { return false }
        let (_, ready) = await enrichWithFanart(
            record: existing,
            artistID: artistID,
            forceRefresh: false,
            fetchPortrait: fetchPortrait
        )
        return ready
    }

    private func enrichWithFanart(
        record: ArtistMetadataRecord,
        artistID: String,
        forceRefresh: Bool,
        fetchPortrait: Bool
    ) async -> (ArtistMetadataRecord, Bool) {
        guard let credentials = fanartCredentialsProvider(),
              let mbid = record.musicBrainzID,
              ArtistMetadataPolicy.isValidMBID(mbid) else {
            return (record, false)
        }
        var updated = record
        let artwork: FanartTvArtistArtwork?
        if !forceRefresh, let cached = record.fanart, cached.mbid == mbid {
            artwork = cached
        } else {
            artwork = try? await fanartClient.fetchArtistArtwork(
                mbid: mbid,
                credentials: credentials,
                languageCode: LibraryInsightStore.languageCode,
                bypassCooldown: forceRefresh
            )
            if let artwork, artwork != updated.fanart {
                updated.fanart = artwork
                save(updated)
            }
        }
        guard let artwork else { return (updated, false) }
        if fanartShowsLogoProvider(), artwork.logoURL != nil {
            _ = await fanartLogoFetcher(artwork, artistID, forceRefresh)
        }
        if fetchPortrait, artwork.thumbURL != nil {
            let portraitData = await fanartPortraitFetcher(artwork, artistID, forceRefresh)
            return (updated, portraitData != nil)
        }
        return (updated, false)
    }

    private func performFetch(
        id: String,
        artistID: String,
        artistName: String,
        albums: [LibraryInsightSubject.AlbumReference],
        forceRefresh: Bool,
        fetchPortrait: Bool
    ) async -> ArtistMetadataRecord? {
        if let existingTask = inFlight[id] {
            return await existingTask.value
        }
        let knownMBID = forceRefresh ? nil : recordsByID[id]?.musicBrainzID
        let existingFanart = forceRefresh ? nil : recordsByID[id]?.fanart
        let client = self.client
        let languageCode = LibraryInsightStore.languageCode
        loadingIDs.insert(id)
        let task = Task<ArtistMetadataRecord?, Never> { [weak self] in
            defer {
                self?.loadingIDs.remove(id)
                self?.inFlight[id] = nil
            }
            do {
                let resolved = try await client.resolveArtist(
                    name: artistName,
                    albums: albums,
                    recordID: id,
                    languageCode: languageCode,
                    knownMBID: knownMBID,
                    includeSummary: false,
                    includePortrait: true
                )
                try Task.checkCancellation()
                guard let self else { return resolved.profile }
                var profile = resolved.profile
                if var current = profile, current.fanart == nil,
                   let existingFanart,
                   existingFanart.mbid == current.musicBrainzID {
                    current.fanart = existingFanart
                    profile = current
                }
                if let profile {
                    self.save(profile)
                }
                let (afterCustom, customPortraitReady) = await self.enrichWithCustomScrapers(
                    record: profile,
                    id: id,
                    artistID: artistID,
                    artistName: artistName,
                    albums: albums,
                    forceRefresh: forceRefresh,
                    fetchPortrait: fetchPortrait
                )
                guard let mergedProfile = afterCustom ?? profile else {
                    self.retryAfterByID[id] = Date().addingTimeInterval(Self.notFoundCooldown)
                    return nil
                }
                let (enriched, fanartPortraitReady) = await self.enrichWithFanart(
                    record: mergedProfile,
                    artistID: artistID,
                    forceRefresh: forceRefresh,
                    fetchPortrait: fetchPortrait && !customPortraitReady
                )
                if fetchPortrait, !customPortraitReady, !fanartPortraitReady,
                   let portrait = enriched.portrait {
                    _ = await self.portraitFetcher(portrait, artistID, forceRefresh)
                }
                return enriched
            } catch is CancellationError {
                return nil
            } catch WikipediaInsightClient.LookupError.unreachable {
                guard let self else { return nil }
                let (fallbackRecord, _) = await self.enrichWithCustomScrapers(
                    record: self.recordsByID[id],
                    id: id,
                    artistID: artistID,
                    artistName: artistName,
                    albums: albums,
                    forceRefresh: forceRefresh,
                    fetchPortrait: fetchPortrait
                )
                if let fallbackRecord { return fallbackRecord }
                self.retryAfterByID[id] = Date().addingTimeInterval(Self.transientFailureCooldown)
                self.failures[id] = String(localized: "library_insight_wikipedia_unreachable")
                return nil
            } catch {
                guard let self else { return nil }
                let (fallbackRecord, _) = await self.enrichWithCustomScrapers(
                    record: self.recordsByID[id],
                    id: id,
                    artistID: artistID,
                    artistName: artistName,
                    albums: albums,
                    forceRefresh: forceRefresh,
                    fetchPortrait: fetchPortrait
                )
                if let fallbackRecord { return fallbackRecord }
                self.retryAfterByID[id] = Date().addingTimeInterval(Self.transientFailureCooldown)
                self.failures[id] = String(localized: "library_insight_wikipedia_failed")
                return nil
            }
        }
        inFlight[id] = task
        return await task.value
    }

    private func touch(_ id: String) {
        recency.removeAll { $0 == id }
        recency.append(id)
        while recency.count > Self.maxCachedRecords {
            let evicted = recency.removeFirst()
            recordsByID[evicted] = nil
        }
    }

    private func loadFromDisk() {
        guard let storageURL,
              let data = try? Data(contentsOf: storageURL),
              let records = try? JSONDecoder.artistMetadata.decode([ArtistMetadataRecord].self, from: data) else {
            return
        }
        let bounded = records
            .sorted { $0.updatedAt < $1.updatedAt }
            .suffix(Self.maxCachedRecords)
        for record in bounded {
            recordsByID[record.id] = record
            recency.append(record.id)
        }
    }

    private func schedulePersist() {
        guard let storageURL else { return }
        persistTask?.cancel()
        let snapshot = Array(recordsByID.values)
        persistTask = Task.detached(priority: .utility) {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            do {
                try FileManager.default.createDirectory(
                    at: storageURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let data = try JSONEncoder.artistMetadata.encode(snapshot)
                try data.write(to: storageURL, options: .atomic)
            } catch {
                // Disk cache persistence is best-effort; retry on next mutation.
            }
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
