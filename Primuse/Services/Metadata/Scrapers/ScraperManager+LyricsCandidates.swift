import Foundation
import PrimuseKit

// MARK: - Lyrics candidates (manual search)

extension ScraperManager {
    func lyricsSourceCandidates(for song: Song, settings: ScraperSettings, limit: Int = 3) async -> [[LyricLine]] {
        var candidates: [[LyricLine]] = []
        for config in settings.enabledSources where config.type.supportsLyrics {
            guard !Task.isCancelled, candidates.count < max(0, min(limit, 3)) else { break }
            var singleSource = settings
            singleSource.sources = [config]
            let result = await scrapeMetadata(
                title: song.title, artist: song.artistName, album: song.albumTitle,
                duration: song.duration > 0 ? song.duration : nil,
                needs: .init(metadata: false, cover: false, lyrics: true), settings: singleSource
            )
            guard !Task.isCancelled else { break }
            if let lines = result.lyrics, !lines.isEmpty { candidates.append(lines) }
        }
        return candidates
    }

    struct ManualLyricsCandidate: Sendable {
        let config: ScraperSourceConfig
        let item: ScraperSearchItem
        let lyrics: [LyricLine]
    }

    /// 纯歌词源的候选独立于元数据搜索，选中后只应用歌词，不改写歌曲标签。
    /// 结果页把它和自动刮削同时跑，`requests` 由两边共用，同一个源同样的问题只问一次。
    func manualLyricsCandidates(
        title: String,
        artist: String?,
        album: String?,
        duration: TimeInterval?,
        settings: ScraperSettings,
        requests: ScrapeRequestMemo? = nil
    ) async -> [ManualLyricsCandidate] {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let requests = requests ?? ScrapeRequestMemo()
        var candidates: [ManualLyricsCandidate] = []
        let sources = settings.enabledSources.filter { $0.type.supportsManualLyricsCandidates }
        for config in sources {
            guard !Task.isCancelled else { return [] }
            let scope = requests.scope(.lyricsCandidates, config, title: title, artist: artist)
            defer { scope.log() }
            await prefetchLyricsCandidates(sources, from: config, title: title, artist: artist, album: album,
                                           duration: duration, requests)
            if await isBackingOff(config) || isCircuitOpen(config) { continue }
            let scraper = getScraper(for: config)
            do {
                if config.type == .amll || config.type == .lrclib {
                    let search = try await requests.search(scraper, scope, query: title, artist: artist, album: album,
                                                           limit: Self.manualCandidateLimit(for: config.type))
                    registerSuccess(config)
                    for item in search.items {
                        try Task.checkCancellation()
                        let fetched = try await requests.lyrics(scraper, scope, id: item.externalId)
                        registerSuccess(config)
                        guard let fetched, let lines = parseLyrics(fetched), !lines.isEmpty,
                              (config.type == .lrclib || AMLLLyricsLookupPolicy.lyricsFit(
                                lastLyricEnd: lines.compactMap(\.endTime).max(),
                                songDuration: duration,
                                // 手动候选由用户确认歌手别名；仍拦截明显不合时长的版本。
                                artistKnown: true
                              )) else { continue }
                        candidates.append(ManualLyricsCandidate(config: config, item: item, lyrics: lines))
                    }
                } else if let directScraper = scraper as? any DirectLyricsLookup {
                    let fetched = try await requests.directLyrics(
                        directScraper, scope, title: Self.cleanTitle(title), artist: artist, album: album, duration: duration
                    )
                    registerSuccess(config)
                    guard let fetched, fetched.hasLyrics,
                          let lines = parseLyrics(fetched), !lines.isEmpty else { continue }
                    let item = ScraperSearchItem(
                        externalId: [title, artist ?? ""].joined(separator: "|"),
                        source: config.type, title: title, artist: artist
                    )
                    candidates.append(ManualLyricsCandidate(config: config, item: item, lyrics: lines))
                }
            } catch {
                if isCancellation(error) { return [] }
                plog("🎤 [\(config.type.displayName)] manual lyrics candidate failed: \(error.localizedDescription)")
                await SSLTrustStore.shared.handleSSLErrorIfNeeded(error)
                handleFailure(error, config: config)
            }
        }
        return candidates
    }

    /// 歌词源分别接收歌名和歌手，搜索框里是一整串。末尾还是这首歌原来的歌手
    /// (刮削页给的初始关键词就是「歌名 歌手」)就把前面当歌名; 只剩歌名时沿用原来的歌手;
    /// 开头还是这首歌原来的歌名、后面空格隔开另一个名字(把初始关键词里的歌手改成了别人)，
    /// 后面那段当歌手; 别的写法按「歌手 - 歌名」拆, 拆不开整串当歌名。
    static func lyricsLookupIdentity(
        query: String,
        title: String,
        artist: String?
    ) -> (title: String, artist: String?) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let knownArtist = artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let separators = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-–—·"))
        if !knownArtist.isEmpty,
           let range = trimmed.range(of: knownArtist, options: [.caseInsensitive, .anchored, .backwards]) {
            let head = cleanTitle(String(trimmed[..<range.lowerBound])
                .trimmingCharacters(in: separators),
                preservingVersionMarkers: true)
            if !head.isEmpty {
                let identity = searchTitleArtist(head, artist: nil, preservingVersionMarkers: true)
                return (identity.title, identity.artist ?? knownArtist)
            }
        }
        if !knownArtist.isEmpty,
           normalizeComparableText(trimmed) == normalizeComparableText(title) {
            return (cleanTitle(trimmed, preservingVersionMarkers: true), knownArtist)
        }
        if let split = titleThenArtist(trimmed, knownTitle: title, separators: separators) {
            return split
        }
        return searchTitleArtist(trimmed, artist: nil, preservingVersionMarkers: true)
    }

    /// 「歌名 歌手」里的歌名就是这首歌原来的歌名：开头对上、紧跟空格或分隔符，后面那段是一个名字
    /// (不是「(Live)」「- Remix」这类版本说明，也不带括号) 才拆。
    private static func titleThenArtist(_ query: String, knownTitle: String,
                                        separators: CharacterSet) -> (title: String, artist: String?)? {
        let title = knownTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty,
              let range = query.range(of: title, options: [.caseInsensitive, .anchored]),
              range.upperBound < query.endIndex,
              let boundary = query[range.upperBound...].unicodeScalars.first,
              separators.contains(boundary) else { return nil }
        let tail = String(query[range.upperBound...]).trimmingCharacters(in: separators)
        guard !tail.isEmpty, tail.rangeOfCharacter(from: CharacterSet(charactersIn: "()（）[]【】")) == nil,
              ExternalTrackMatchPolicy.splitTitle(tail).markers.isEmpty, !isVersionNote(tail) else { return nil }
        return (cleanTitle(String(query[range]), preservingVersionMarkers: true), tail)
    }

    /// 歌名后面不带括号直接写的版本说明(「Live」「Acoustic Ver.」「伴奏」)。只认整段都是这类词，
    /// 歌手名里碰巧含这几个字母(Olivia、Clive)不算。
    private static func isVersionNote(_ text: String) -> Bool {
        let words = text.lowercased().split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "_" }).map(String.init)
        guard !words.isEmpty else { return false }
        return words.allSatisfy { versionNoteWords.contains($0) || $0.hasSuffix("版") }
    }

    private static let versionNoteWords: Set<String> = [
        "live", "remix", "mix", "acoustic", "unplugged", "instrumental", "inst", "inst.", "karaoke", "demo",
        "cover", "edit", "version", "ver", "ver.", "remaster", "remastered", "sped", "up", "slowed",
        "伴奏", "现场", "現場", "混音", "翻唱", "纯音乐", "純音樂", "小样", "小樣", "不插电", "不插電",
    ]

    static func manualSearchIdentity(query: String, title: String, artist: String?, source: MusicScraperType) -> (title: String, artist: String?) {
        source.isBuiltIn ? lyricsLookupIdentity(query: query, title: title, artist: artist) : (query, nil)
    }
}
