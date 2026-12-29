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
        case reset
    }

    private struct InFlightFetch {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<FetchOutcome, Never>]
    }

    private static let defaultTTL: TimeInterval = 24 * 3_600
    private static let defaultFailureCooldown: TimeInterval = 10 * 60
    private static let maxStaleCancelRetries = 2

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
    private var inFlight: [String: InFlightFetch] = [:]
    private var stateGeneration: UInt64 = 0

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
    var inFlightWaiterCount: Int { inFlight.values.reduce(0) { $0 + $1.waiters.count } }

    func reset() {
        stateGeneration &+= 1
        cache.removeAll()
        lruOrder.removeAll()
        retryAfter.removeAll()
        retryOrder.removeAll()
        let active = inFlight
        inFlight.removeAll()
        for entry in active.values {
            entry.task.cancel()
            for continuation in entry.waiters.values {
                continuation.resume(returning: .reset)
            }
        }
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

        var staleCancelRetries = 0
        while !Task.isCancelled {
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

            let waiterID = UUID()
            let outcome: FetchOutcome = await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<FetchOutcome, Never>) in
                    guard !Task.isCancelled else {
                        continuation.resume(returning: .cancelled)
                        return
                    }
                    joinOrStartInFlight(
                        key: key,
                        artistName: normalized,
                        limit: boundedLimit,
                        waiterID: waiterID,
                        continuation: continuation
                    )
                }
            } onCancel: {
                Task { await self.cancelWaiter(waiterID, for: key) }
            }

            guard !Task.isCancelled else { return [] }

            switch outcome {
            case .entries(let entries):
                return Array(entries.prefix(boundedLimit))
            case .failed, .reset:
                return []
            case .cancelled:
                guard staleCancelRetries < Self.maxStaleCancelRetries else { return [] }
                staleCancelRetries += 1
            }
        }
        return []
    }

    private func joinOrStartInFlight(
        key: String,
        artistName: String,
        limit: Int,
        waiterID: UUID,
        continuation: CheckedContinuation<FetchOutcome, Never>
    ) {
        if var existing = inFlight[key] {
            existing.waiters[waiterID] = continuation
            inFlight[key] = existing
            return
        }

        let fetchID = UUID()
        let generation = stateGeneration
        let fetch = fetchSimilar
        let task = Task<Void, Never> { [weak self] in
            let outcome: FetchOutcome
            do {
                let entries = try await fetch(artistName, limit)
                outcome = Task.isCancelled ? .cancelled : .entries(entries)
            } catch {
                outcome = Task.isCancelled ? .cancelled : .failed
            }
            guard let self else { return }
            await self.finishInFlight(
                fetchID: fetchID,
                for: key,
                outcome: outcome,
                generation: generation
            )
        }
        inFlight[key] = InFlightFetch(
            id: fetchID,
            task: task,
            waiters: [waiterID: continuation]
        )
    }

    private func cancelWaiter(_ waiterID: UUID, for key: String) {
        guard var existing = inFlight[key],
              let continuation = existing.waiters.removeValue(forKey: waiterID) else {
            return
        }
        continuation.resume(returning: .cancelled)
        if existing.waiters.isEmpty {
            inFlight[key] = nil
            existing.task.cancel()
        } else {
            inFlight[key] = existing
        }
    }

    private func finishInFlight(
        fetchID: UUID,
        for key: String,
        outcome: FetchOutcome,
        generation: UInt64
    ) {
        let activeEntry: InFlightFetch?
        if inFlight[key]?.id == fetchID {
            activeEntry = inFlight.removeValue(forKey: key)
        } else {
            activeEntry = nil
        }

        if generation == stateGeneration {
            let completedAt = now()
            switch outcome {
            case .cancelled, .reset:
                break
            case .entries(let entries) where !entries.isEmpty:
                let bounded = Array(entries.prefix(SimilarArtistsPolicy.maxCandidateLimit))
                storeCache(bounded, for: key, at: completedAt)
            case .entries, .failed:
                if activeEntry != nil {
                    recordFailure(for: key, at: completedAt)
                }
            }
        }

        if let activeEntry {
            for continuation in activeEntry.waiters.values {
                continuation.resume(returning: outcome)
            }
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

    #if !os(tvOS)
    @MainActor
    static func currentNetworkConditions(
        defaults: UserDefaults = .standard,
        network: NetworkMonitor = .shared,
        sourceManager: SourceManager = AppServices.shared.sourceManager
    ) -> SimilarArtistsNetworkConditions {
        SimilarArtistsNetworkConditions(
            isFeatureEnabled: SimilarArtistsPreferences.isEnabled(defaults: defaults),
            isOfflineMode: sourceManager.isGlobalOfflineMode,
            allowsAutomaticInternetRequests: network.allowsAutomaticInternetRequests,
            isConstrained: network.isConstrained
        )
    }
    #else
    @MainActor
    static func currentNetworkConditions(
        defaults: UserDefaults = .standard,
        isFeatureEnabled: Bool? = nil,
        isOfflineMode: Bool = false,
        isNetworkUnavailable: Bool? = nil,
        isConstrained: Bool? = nil
    ) -> SimilarArtistsNetworkConditions {
        SimilarArtistsNetworkConditions(
            isFeatureEnabled: isFeatureEnabled ?? SimilarArtistsPreferences.isEnabled(defaults: defaults),
            isOfflineMode: isOfflineMode,
            allowsAutomaticInternetRequests: !(isNetworkUnavailable ?? (TVNetworkPathRecorder.state.isReachable != true)),
            isConstrained: isConstrained ?? TVNetworkPathRecorder.state.isConstrained
        )
    }
    #endif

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
