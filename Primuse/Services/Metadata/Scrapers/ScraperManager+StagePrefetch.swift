import Foundation
import PrimuseKit

/// 一段刮削按什么去问：写着的歌名、清理过的歌名、歌手、专辑、时长，以及歌词段要用的元数据歌名。
/// 提前发请求的一侧和正式按顺序结算的一侧用同一份，算出来的请求才对得上。
struct ScrapeLookup: Sendable {
    var title: String
    var cleanedTitle: String
    var artist: String?
    var album: String?
    var duration: TimeInterval?
    var searchLimit: Int
    var collectingReview: Bool
    var detailTitle: String?

    var durationMs: Int? {
        guard let duration, duration > 0 else { return nil }
        return Int(exactly: (duration * 1000).rounded(.down))
    }

    /// 歌词段区分按哪个身份问的：元数据改了歌名之后再问是另一回，时限重新算。
    var lyricsVariant: String { detailTitle ?? title }

    /// 直接按歌名取词的源用的歌名和歌手：内置源按元数据给的歌名（保留版本说明），别的源按清理过的歌名。
    func directLyricsIdentity(for type: MusicScraperType) -> (title: String, artist: String?) {
        type.isBuiltIn
            ? ScraperManager.searchTitleArtist(detailTitle ?? title, artist: artist, preservingVersionMarkers: true)
            : (title: cleanedTitle, artist: artist)
    }
}

/// 结果页这类有人等着看的刮削：同一段里接下来的几个源先把请求发出去，正式结算时直接拿结果。
/// 发什么请求按正式结算时同样的规则算；算岔了也只是多发一个请求，结算照旧自己去问，结果不变。
extension ScraperManager {
    func prefetchMetadata(_ sources: [ScraperSourceConfig], from current: ScraperSourceConfig,
                          _ lookup: ScrapeLookup, _ requests: ScrapeRequestMemo) async {
        for config in await upcoming(sources, from: current, requests) {
            let scraper = getScraper(for: config)
            let scope = requests.scope(.metadata, config, title: lookup.cleanedTitle, artist: lookup.artist)
            requests.drive(scope) { memo in
                guard let search = await memo.peekSearch(scraper, scope, query: lookup.cleanedTitle, artist: lookup.artist,
                                                         album: nil, limit: lookup.searchLimit) else { return }
                let confident = search.items.filter {
                    ScraperManager.isConfidentAutoMatch($0, title: lookup.cleanedTitle, artist: lookup.artist,
                                                        durationMs: lookup.durationMs, writtenTitle: lookup.title)
                }
                guard let primary = ScraperManager.topMatches(
                    in: confident, title: lookup.cleanedTitle, artist: lookup.artist, durationMs: lookup.durationMs,
                    maxCount: 1, album: lookup.album, writtenTitle: lookup.title
                ).first else { return }
                memo.warm(.detail(scraper, config, id: primary.externalId))
            }
        }
    }

    func prefetchExtraDetails(_ candidates: [PendingMetadataCandidate], from index: Int,
                              _ lookup: ScrapeLookup, _ requests: ScrapeRequestMemo) async {
        guard requests.isConcurrent else { return }
        for candidate in candidates.dropFirst(index).prefix(requests.width) {
            let config = candidate.config
            if await isBackingOff(config) || isCircuitOpen(config) { continue }
            _ = requests.scope(.extraDetails, config, title: lookup.cleanedTitle, artist: lookup.artist)
            requests.warm(.detail(getScraper(for: config), config, id: candidate.item.externalId))
        }
    }

    /// 结果页的封面段：先拿这个源的候选（元数据段列过的，或者再搜一次），再给推荐的那一条取原图地址。
    func prefetchReviewCovers(_ sources: [ScraperSourceConfig], from current: ScraperSourceConfig, details: [ScraperDetail],
                              listed: [String: [ScraperSearchItem]], album: String?,
                              _ lookup: ScrapeLookup, _ requests: ScrapeRequestMemo) async {
        for config in await upcoming(sources, from: current, requests) {
            let scraper = getScraper(for: config)
            let scope = requests.scope(.cover, config, title: lookup.cleanedTitle, artist: lookup.artist)
            let detailed = details.filter { $0.source == config.type }.map { Self.searchItem(from: $0) }
            let searched = listed[config.id]
            requests.drive(scope) { memo in
                var items = detailed + (searched ?? [])
                if searched == nil {
                    guard let search = await memo.peekSearch(scraper, scope, query: lookup.cleanedTitle, artist: lookup.artist,
                                                             album: nil, limit: lookup.searchLimit) else { return }
                    items = search.items
                }
                guard let best = ScraperManager.reviewCoverRanking(items, lookup, album: album).best else { return }
                memo.warm(.coverArt(scraper, config, id: best.externalId))
            }
        }
    }

    func prefetchLyrics(_ sources: [ScraperSourceConfig], from current: ScraperSourceConfig?,
                        _ lookup: ScrapeLookup, _ requests: ScrapeRequestMemo) async {
        guard let current = current ?? sources.first else { return }
        for config in await upcoming(sources, from: current, requests) {
            let scraper = getScraper(for: config)
            let scope = requests.scope(.lyrics, config, title: lookup.cleanedTitle, artist: lookup.artist,
                                       variant: lookup.lyricsVariant)
            if config.type.usesDirectLyricsLookup {
                guard let direct = scraper as? any DirectLyricsLookup else { continue }
                let identity = lookup.directLyricsIdentity(for: config.type)
                requests.warm(.directLyrics(direct, config, title: identity.title, artist: identity.artist,
                                            album: lookup.album, duration: lookup.duration))
                continue
            }
            requests.drive(scope) { memo in
                guard let search = await memo.peekSearch(scraper, scope, query: lookup.cleanedTitle, artist: lookup.artist,
                                                         album: nil, limit: lookup.searchLimit) else { return }
                for candidate in ScraperManager.lyricsCandidates(in: search.items, lookup).candidates {
                    memo.warm(.lyrics(scraper, config, id: candidate.externalId))
                }
            }
        }
    }

    /// 结果页的手动歌词候选：AMLL、LRCLIB 先搜再取每一条，歌词 API 直接按歌名取。
    func prefetchLyricsCandidates(_ sources: [ScraperSourceConfig], from current: ScraperSourceConfig, title: String,
                                  artist: String?, album: String?, duration: TimeInterval?, _ requests: ScrapeRequestMemo) async {
        for config in await upcoming(sources, from: current, requests) {
            let scraper = getScraper(for: config)
            let scope = requests.scope(.lyricsCandidates, config, title: title, artist: artist)
            if config.type == .amll || config.type == .lrclib {
                let limit = Self.manualCandidateLimit(for: config.type)
                requests.drive(scope) { memo in
                    guard let search = await memo.peekSearch(scraper, scope, query: title, artist: artist,
                                                             album: album, limit: limit) else { return }
                    for item in search.items { memo.warm(.lyrics(scraper, config, id: item.externalId)) }
                }
            } else if let direct = scraper as? any DirectLyricsLookup {
                requests.warm(.directLyrics(direct, config, title: Self.cleanTitle(title), artist: artist,
                                            album: album, duration: duration))
            }
        }
    }

    /// 歌词段搜索型的源挑哪几条候选去取歌词：结果页全列出来只排序，自动挑中的那份只认过了身份门槛的。
    static func lyricsCandidates(in items: [ScraperSearchItem],
                                 _ lookup: ScrapeLookup) -> (candidates: [ScraperSearchItem], confident: Set<String>) {
        let confident = items.filter {
            isConfidentAutoMatch($0, title: lookup.cleanedTitle, artist: lookup.artist,
                                 durationMs: lookup.durationMs, writtenTitle: lookup.title)
        }
        let candidates = topMatches(
            in: lookup.collectingReview ? items : confident, title: lookup.cleanedTitle, artist: lookup.artist,
            durationMs: lookup.durationMs, maxCount: 3, album: lookup.album, writtenTitle: lookup.title
        )
        return (candidates, Set(confident.map(\.externalId)))
    }

    /// 结果页一个源的封面候选：全列出来只排序（同一条只列一次），推荐的是过了身份门槛、又是同一张专辑的第一条。
    static func reviewCoverRanking(_ items: [ScraperSearchItem], _ lookup: ScrapeLookup,
                                   album: String?) -> (ranked: [ScraperSearchItem], best: ScraperSearchItem?) {
        var seenIDs: Set<String> = []
        let ranked = topMatches(in: items, title: lookup.cleanedTitle, artist: lookup.artist, durationMs: lookup.durationMs,
                                maxCount: items.count, album: album, writtenTitle: lookup.title)
            .filter { seenIDs.insert($0.externalId).inserted }.prefix(lookup.searchLimit)
        return (Array(ranked), ranked.first { isRecommendableCover($0, lookup, album: album) })
    }

    static func isRecommendableCover(_ item: ScraperSearchItem, _ lookup: ScrapeLookup, album: String?) -> Bool {
        ScraperIdentity.albumTier(album, item.album) != 2
            && isConfidentAutoMatch(item, title: lookup.cleanedTitle, artist: lookup.artist,
                                    durationMs: lookup.durationMs, writtenTitle: lookup.title)
    }

    static func manualCandidateLimit(for type: MusicScraperType) -> Int {
        type == .lrclib ? 20 : AMLLLyricsLookupPolicy.maximumLyricsFetches
    }

    /// 同一段里从当前这个源起的几个源（最多 `width` 个），正在冷却或熔断的不算，和正式轮到它时一样跳过。
    private func upcoming(_ sources: [ScraperSourceConfig], from current: ScraperSourceConfig,
                          _ requests: ScrapeRequestMemo) async -> [ScraperSourceConfig] {
        guard requests.isConcurrent, let index = sources.firstIndex(where: { $0.id == current.id }) else { return [] }
        var ready: [ScraperSourceConfig] = []
        for config in sources[index...].prefix(requests.width) {
            if await isBackingOff(config) || isCircuitOpen(config) { continue }
            ready.append(config)
        }
        return ready
    }
}
