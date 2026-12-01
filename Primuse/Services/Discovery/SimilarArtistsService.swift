import Foundation
import PrimuseKit

/// 按艺人查 Last.fm 相似艺人并做有界缓存，供艺人详情页筛选曲库内存在的相似艺人。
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

    private static let ttl: TimeInterval = 24 * 3_600
    private static let failureCooldown: TimeInterval = 10 * 60
    private static let cacheLimit = 60

    private let fetchSimilar: @Sendable (String, Int) async throws -> [Entry]
    private var cache: [String: CacheEntry] = [:]
    private var lruOrder: [String] = []
    private var retryAfter: [String: Date] = [:]
    private var inFlight: [String: Task<[Entry], Never>] = [:]

    init(
        api: LastFmSimilarAPI = LastFmSimilarAPI(),
        fetchSimilar: (@Sendable (String, Int) async throws -> [Entry])? = nil
    ) {
        if let fetchSimilar {
            self.fetchSimilar = fetchSimilar
        } else {
            self.fetchSimilar = { artist, limit in
                let raw = try await api.similarArtistTracks(artist: artist, limit: limit)
                return raw.map { Entry(name: $0.artist, match: $0.match, lastFmURL: $0.lastFmURL) }
            }
        }
    }

    func similarArtists(for artistName: String, limit: Int = 50) async -> [Entry] {
        let trimmed = artistName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !PlaceholderArtistPolicy.isPlaceholder(trimmed),
              !TagCleanupPolicy.isPlaceholder(trimmed) else { return [] }

        let key = ArtistIdentityPolicy.groupingKey(trimmed)
        guard !key.isEmpty else { return [] }

        let now = Date()
        if let cached = cache[key], now.timeIntervalSince(cached.fetchedAt) < Self.ttl {
            touch(key)
            return cached.entries
        }
        if let blockedUntil = retryAfter[key], blockedUntil > now {
            return []
        }
        if let existing = inFlight[key] {
            return await existing.value
        }

        let fetch = fetchSimilar
        let task = Task<[Entry], Never> {
            do {
                let entries = try await fetch(trimmed, limit)
                return Task.isCancelled ? [] : entries
            } catch {
                return []
            }
        }
        inFlight[key] = task
        let entries = await task.value
        inFlight[key] = nil

        guard !Task.isCancelled else { return [] }
        if !entries.isEmpty {
            cache[key] = CacheEntry(entries: entries, fetchedAt: Date())
            retryAfter[key] = nil
            touch(key)
        } else {
            retryAfter[key] = Date().addingTimeInterval(Self.failureCooldown)
        }
        return entries
    }

    /// 把相似艺人候选按点查匹配到用户曲库内可见艺人（零整库扫描），排除本人并去重。
    @MainActor
    static func matchingLibraryArtists(
        for artist: Artist,
        candidates: [Entry],
        in library: MusicLibrary,
        limit: Int = 12
    ) -> [Artist] {
        guard limit > 0, !candidates.isEmpty else { return [] }
        let selfKey = ArtistIdentityPolicy.groupingKey(artist.name)
        var seenIDs: Set<String> = [artist.id]
        var seenKeys: Set<String> = [selfKey]
        var result: [Artist] = []
        for candidate in candidates {
            let candidateKey = ArtistIdentityPolicy.groupingKey(candidate.name)
            guard !candidateKey.isEmpty, !seenKeys.contains(candidateKey) else { continue }
            guard let matched = library.visibleArtist(named: candidate.name) else { continue }
            let matchedKey = ArtistIdentityPolicy.groupingKey(matched.name)
            guard seenIDs.insert(matched.id).inserted,
                  seenKeys.insert(matchedKey).inserted else { continue }
            result.append(matched)
            if result.count == limit { break }
        }
        return result
    }

    private func touch(_ key: String) {
        lruOrder.removeAll { $0 == key }
        lruOrder.append(key)
        while lruOrder.count > Self.cacheLimit {
            cache[lruOrder.removeFirst()] = nil
        }
    }
}
