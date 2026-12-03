import Foundation
import PrimuseKit

/// 按艺人查 Last.fm 相似艺人并做有界缓存，供艺人详情页在主线程外批量匹配曲库内可见艺人。
actor SimilarArtistsService {
    static let shared = SimilarArtistsService()

    struct Entry: Sendable, Hashable {
        let name: String
        let match: Double
        let lastFmURL: URL?
    }

    private struct CacheEntry {
        let entries: [Entry]
        let fetchedAt: Date
    }

    private enum FetchOutcome: Sendable {
        case entries([Entry])
        case cancelled
        case failed
    }

    private static let defaultTTL: TimeInterval = 24 * 3_600
    private static let defaultFailureCooldown: TimeInterval = 10 * 60

    private let fetchSimilar: @Sendable (String, Int) async throws -> [Entry]
    private let cacheLimit: Int
    private let failureCacheLimit: Int
    private let ttl: TimeInterval
    private let failureCooldown: TimeInterval
    private let now: @Sendable () -> Date

    private var cache: [String: CacheEntry] = [:]
    private var lruOrder: [String] = []
    private var retryAfter: [String: Date] = [:]
    private var retryOrder: [String] = []
    private var inFlight: [String: Task<FetchOutcome, Never>] = [:]

    init(
        api: LastFmSimilarAPI = LastFmSimilarAPI(),
        fetchSimilar: (@Sendable (String, Int) async throws -> [Entry])? = nil,
        cacheLimit: Int = SimilarArtistsPolicy.defaultCacheLimit,
        failureCacheLimit: Int = SimilarArtistsPolicy.defaultFailureCacheLimit,
        ttl: TimeInterval = defaultTTL,
        failureCooldown: TimeInterval = defaultFailureCooldown,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        if let fetchSimilar {
            self.fetchSimilar = fetchSimilar
        } else {
            self.fetchSimilar = { artist, limit in
                let raw = try await api.similarArtistTracks(artist: artist, limit: limit)
                return raw.map { Entry(name: $0.artist, match: $0.match, lastFmURL: $0.lastFmURL) }
            }
        }
        self.cacheLimit = max(0, cacheLimit)
        self.failureCacheLimit = max(0, failureCacheLimit)
        self.ttl = max(0, ttl)
        self.failureCooldown = max(0, failureCooldown)
        self.now = now
    }

    var cacheCount: Int { cache.count }
    var failureCooldownCount: Int { retryAfter.count }

    func reset() {
        cache.removeAll()
        lruOrder.removeAll()
        retryAfter.removeAll()
        retryOrder.removeAll()
        for task in inFlight.values {
            task.cancel()
        }
        inFlight.removeAll()
    }

    func similarArtists(
        for artistName: String,
        limit: Int = SimilarArtistsPolicy.maxCandidateLimit,
        conditions: SimilarArtistsNetworkConditions
    ) async -> [Entry] {
        guard conditions.isFeatureEnabled else { return [] }
        let boundedLimit = min(max(0, limit), SimilarArtistsPolicy.maxCandidateLimit)
        guard boundedLimit > 0,
              let normalized = SimilarArtistsPolicy.normalizedArtistName(artistName),
              let key = SimilarArtistsPolicy.cacheKey(for: normalized) else { return [] }

        let currentTime = now()
        if let cached = cache[key] {
            if currentTime.timeIntervalSince(cached.fetchedAt) < ttl {
                touchCache(key)
                return Array(cached.entries.prefix(boundedLimit))
            }
            cache[key] = nil
            lruOrder.removeAll { $0 == key }
        }

        guard conditions.allowsRemoteLookup else { return [] }

        if let blockedUntil = retryAfter[key] {
            if blockedUntil > currentTime {
                return []
            }
            retryAfter[key] = nil
            retryOrder.removeAll { $0 == key }
        }

        if let existing = inFlight[key] {
            let outcome = await existing.value
            guard !Task.isCancelled else { return [] }
            if case .entries(let entries) = outcome {
                return Array(entries.prefix(boundedLimit))
            }
            return []
        }

        let fetch = fetchSimilar
        let task = Task<FetchOutcome, Never> {
            do {
                let entries = try await fetch(normalized, boundedLimit)
                return Task.isCancelled ? .cancelled : .entries(entries)
            } catch is CancellationError {
                return .cancelled
            } catch {
                return .failed
            }
        }
        inFlight[key] = task
        let outcome = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        inFlight[key] = nil

        let completedAt = now()
        switch outcome {
        case .cancelled:
            return []
        case .entries(let entries) where !entries.isEmpty:
            let bounded = Array(entries.prefix(SimilarArtistsPolicy.maxCandidateLimit))
            storeCache(bounded, for: key, at: completedAt)
            return Task.isCancelled ? [] : Array(bounded.prefix(boundedLimit))
        case .entries, .failed:
            guard !Task.isCancelled else { return [] }
            recordFailure(for: key, at: completedAt)
            return []
        }
    }

    func matchingLibraryArtists(
        for artist: Artist,
        reader: LibraryCatalogReader?,
        conditions: SimilarArtistsNetworkConditions,
        candidateLimit: Int = SimilarArtistsPolicy.maxCandidateLimit,
        resultLimit: Int = SimilarArtistsPolicy.defaultResultLimit
    ) async -> [Artist] {
        guard conditions.isFeatureEnabled,
              resultLimit > 0,
              let reader else { return [] }
        let candidates = await similarArtists(
            for: artist.name,
            limit: candidateLimit,
            conditions: conditions
        )
        guard !Task.isCancelled, !candidates.isEmpty else { return [] }
        return await Self.matchingLibraryArtists(
            for: artist,
            candidates: candidates,
            reader: reader,
            limit: resultLimit
        )
    }

    /// 在主线程外批量查询曲库目录，把最多 50 位相似艺人候选匹配到可见艺人，排除本人并去重。
    static func matchingLibraryArtists(
        for artist: Artist,
        candidates: [Entry],
        reader: LibraryCatalogReader,
        limit: Int = SimilarArtistsPolicy.defaultResultLimit
    ) async -> [Artist] {
        guard limit > 0, !candidates.isEmpty else { return [] }
        let candidateNames = Array(candidates.prefix(SimilarArtistsPolicy.maxCandidateLimit).map(\.name))
        let artistID = artist.id
        let artistName = artist.name
        do {
            return try await reader.read { catalog in
                try catalog.matchingVisibleArtists(
                    candidateNames: candidateNames,
                    excludingArtistID: artistID,
                    excludingArtistName: artistName,
                    limit: limit
                )
            }
        } catch {
            return []
        }
    }

    @MainActor
    static func currentNetworkConditions(
        defaults: UserDefaults = .standard,
        network: NetworkMonitor = .shared
    ) -> SimilarArtistsNetworkConditions {
        let wifiOnly = defaults.object(forKey: MetadataBackfillService.wifiOnlyDefaultsKey) as? Bool ?? true
        return SimilarArtistsNetworkConditions(
            isFeatureEnabled: SimilarArtistsPreferences.isEnabled(defaults: defaults),
            allowsAutomaticInternetRequests: network.allowsAutomaticInternetRequests,
            isConstrained: network.isConstrained,
            isMeteredNetwork: network.isOnMeteredNetwork || network.isExpensive,
            wifiOnlyOnCellular: wifiOnly
        )
    }

    private func storeCache(_ entries: [Entry], for key: String, at timestamp: Date) {
        retryAfter[key] = nil
        retryOrder.removeAll { $0 == key }
        guard cacheLimit > 0 else {
            cache.removeAll()
            lruOrder.removeAll()
            return
        }
        cache[key] = CacheEntry(entries: entries, fetchedAt: timestamp)
        touchCache(key)
    }

    private func touchCache(_ key: String) {
        lruOrder.removeAll { $0 == key }
        lruOrder.append(key)
        while lruOrder.count > cacheLimit {
            let evicted = lruOrder.removeFirst()
            cache[evicted] = nil
        }
    }

    private func recordFailure(for key: String, at timestamp: Date) {
        if !retryAfter.isEmpty {
            retryOrder.removeAll { existingKey in
                guard let expires = retryAfter[existingKey], expires > timestamp else {
                    retryAfter[existingKey] = nil
                    return true
                }
                return false
            }
        }
        guard failureCacheLimit > 0 else {
            retryAfter.removeAll()
            retryOrder.removeAll()
            return
        }
        retryAfter[key] = timestamp.addingTimeInterval(failureCooldown)
        retryOrder.removeAll { $0 == key }
        retryOrder.append(key)
        while retryOrder.count > failureCacheLimit {
            let evicted = retryOrder.removeFirst()
            retryAfter[evicted] = nil
        }
    }
}
