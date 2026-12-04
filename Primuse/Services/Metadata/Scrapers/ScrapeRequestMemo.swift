import Foundation
import PrimuseKit

/// 一次刮削里各个源发出的请求。元数据、封面、歌词三段常常向同一个源搜同一首歌，结果页的
/// 手动歌词候选和歌词那一段也常问同一个歌词源同样的问题：拿到过的结果在这一次里直接复用，
/// 不再发第二遍。失败不记，后面的段照旧自己再问（和以前一样能重试）。
final class ScrapeRequestMemo: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: ScrapeMemoValue] = [:]

    init() {}

    func search(_ scraper: any MusicScraper, source: ScraperSourceConfig, query: String, artist: String?,
                album: String?, limit: Int) async throws -> ScraperSearchResult {
        let key = Self.key("search", source, [query, artist, album, String(limit)])
        if case .search(let cached)? = cachedValue(key) { return cached }
        let result = try await scraper.search(query: query, artist: artist, album: album, limit: limit)
        store(.search(result), for: key)
        return result
    }

    func directLyrics(_ scraper: any DirectLyricsLookup, source: ScraperSourceConfig, title: String, artist: String?,
                      album: String?, duration: TimeInterval?) async throws -> ScraperLyricsResult? {
        let key = Self.key("direct-lyrics", source, [title, artist, album, duration.map { String($0) }])
        if case .lyrics(let cached)? = cachedValue(key) { return cached }
        let result = try await scraper.fetchLyrics(title: title, artist: artist, album: album, duration: duration)
        store(.lyrics(result), for: key)
        return result
    }

    /// 这一段里这个源从开始到现在用了多久，写进每个源一行的计时日志。
    func clock(_ stage: ScrapeStage, _ source: ScraperSourceConfig, title: String) -> ScrapeSourceClock {
        ScrapeSourceClock(stage: stage, source: source.displayName, title: title, start: .now)
    }

    private func cachedValue(_ key: String) -> ScrapeMemoValue? {
        lock.withLock { values[key] }
    }

    private func store(_ value: ScrapeMemoValue, for key: String) {
        lock.withLock { values[key] = value }
    }

    static func key(_ request: String, _ source: ScraperSourceConfig, _ parts: [String?]) -> String {
        ([request, source.id] + parts.map { $0 ?? "\u{0}" }).joined(separator: "\u{1F}")
    }
}

enum ScrapeMemoValue: Sendable {
    case search(ScraperSearchResult)
    case lyrics(ScraperLyricsResult?)
}

/// 刮削分几段，每段每个源记一行用时。
enum ScrapeStage: String, Sendable {
    case metadata
    case extraDetails = "extra details"
    case cover
    case lyrics
}

/// 一个源在一段里的用时，这个源这一段做完时记一行日志。
struct ScrapeSourceClock: Sendable {
    let stage: ScrapeStage
    let source: String
    let title: String
    let start: ContinuousClock.Instant

    var elapsedMs: Int { Int((ContinuousClock.now - start) / .milliseconds(1)) }

    func log(_ outcome: String = "") {
        plog("Scrape \(stage.rawValue) [\(source)] for '\(title)': \(elapsedMs) ms\(outcome.isEmpty ? "" : ", \(outcome)")")
    }
}
