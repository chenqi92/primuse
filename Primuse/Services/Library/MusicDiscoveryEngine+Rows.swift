import Foundation
import PrimuseKit

/// 推荐引擎排名时逐首要看的字段。装着歌曲模型时是那份 `[Song]`(`SongDiscoveryRows`),不在内存里时是从曲库目录
/// 建的特征表(`TableDiscoveryRows`);位置都是在音乐列表(`musicSongs`、目录的 `.visibleMusic`)里的下标。
/// 两边给的值逐个相同,艺人、专辑归属一一对应(同一套折叠,`DiscoveryFeatureInterner` 与 `RankedArtistKey`
/// 认的是同一个「相等」),所以同一份打分、同一份限量走出来的歌与先后相同。
protocol MusicDiscoveryRows {
    associatedtype ArtistKey: Hashable
    associatedtype AlbumKey: Hashable

    var count: Int { get }
    func id(at position: Int) -> String
    func isPlayable(at position: Int) -> Bool
    func dateAdded(at position: Int) -> Date
    func coldStartFields(at position: Int) -> MusicDiscoveryEngine.ColdStartFields
    func artistKey(at position: Int) -> ArtistKey
    func albumKey(at position: Int, artist: ArtistKey) -> AlbumKey
}

/// 装着歌曲模型时的那份音乐列表。归属按名字现折叠(同一段文本只折叠一次,至多记 1,024 段)。
struct SongDiscoveryRows: MusicDiscoveryRows {
    // crash-pattern: allow library-array-property 只包着调用方手上那份音乐列表(同一块存储,不另复制),排完即放
    let songs: [Song]
    private let texts = TextCache()

    init(_ songs: [Song]) {
        self.songs = songs
    }

    private final class TextCache {
        var normalized: [String: String] = [:]
    }

    enum ArtistKey: Hashable {
        case id(String), name(String), row(Int)
    }

    enum AlbumKey: Hashable {
        case id(String), title(artist: ArtistKey, title: String), row(Int)
    }

    var count: Int { songs.count }
    func id(at position: Int) -> String { songs[position].id }
    func isPlayable(at position: Int) -> Bool { songs[position].isPlayable }
    func dateAdded(at position: Int) -> Date { songs[position].dateAdded }

    func coldStartFields(at position: Int) -> MusicDiscoveryEngine.ColdStartFields {
        let song = songs[position]
        return .init(
            hasCoverArt: song.coverArtFileName?.isEmpty == false, hasArtistName: song.artistName?.isEmpty == false,
            hasAlbumTitle: song.albumTitle?.isEmpty == false, hasGenre: song.genre?.isEmpty == false
        )
    }

    private func key(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let value = texts.normalized[raw] ?? MusicDiscoveryEngine.normalized(raw)
        if texts.normalized.count < 1_024 { texts.normalized[raw] = value }
        return value.isEmpty ? nil : value
    }

    func artistKey(at position: Int) -> ArtistKey {
        let song = songs[position]
        if let id = key(song.artistID) { return .id(id) }
        if let name = key(song.artistName) { return .name(name) }
        return .row(position)
    }

    func albumKey(at position: Int, artist: ArtistKey) -> AlbumKey {
        let song = songs[position]
        if let id = key(song.albumID) { return .id(id) }
        if let title = key(song.albumTitle) { return .title(artist: artist, title: title) }
        return .row(position)
    }
}

/// 从曲库目录建的特征表:艺人、专辑归属直接是表里的身份(与上面按名字认的一一对应)。
struct TableDiscoveryRows: MusicDiscoveryRows {
    let table: DiscoveryFeatureTable
    private let hasArtistName: DiscoveryFlagColumn
    private let hasAlbumTitle: DiscoveryFlagColumn
    private let hasGenre: DiscoveryFlagColumn

    init(_ table: DiscoveryFeatureTable) {
        self.table = table
        hasArtistName = table.hasArtistName
        hasAlbumTitle = table.hasAlbumTitle
        hasGenre = table.hasGenre
    }

    var count: Int { table.count }
    func id(at position: Int) -> String { table.ids[position] }
    func isPlayable(at position: Int) -> Bool { table.playable[position] }
    func dateAdded(at position: Int) -> Date { table.dateAdded[position] }

    func coldStartFields(at position: Int) -> MusicDiscoveryEngine.ColdStartFields {
        .init(hasCoverArt: table.hasCoverArt[position], hasArtistName: hasArtistName[position],
              hasAlbumTitle: hasAlbumTitle[position], hasGenre: hasGenre[position])
    }

    func artistKey(at position: Int) -> Int64 { table.artistIdentity[position] }
    func albumKey(at position: Int, artist: Int64) -> Int64 { table.albumIdentity[position] }
}

extension MusicDiscoveryEngine.RecommendationSnapshot {
    /// `makeInput()` 的做法,能播的种子在 `rows` 里认(装着模型时是 `songs` 本身,不在时是目录建的特征表)。
    func makeInput<Rows: MusicDiscoveryRows>(rows: Rows) -> MusicDiscoveryEngine.RecommendationInput {
        func entries(in range: PlayHistoryStore.Range) -> [PlayHistoryStore.Entry] {
            let cutoff = range.startDate(now: now)
            return historyEntries.filter { $0.playedAt.timeIntervalSinceReferenceDate >= cutoff.timeIntervalSinceReferenceDate && $0.playedAt.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate }
        }
        let monthEntries = entries(in: .month)
        // 种子不必先认同一首歌（几处在主线程上取），两份各当一个种子也无妨。
        let topSongs = PlayHistoryStore.rankedItems(from: entries(in: .year), category: .songs, limit: 12, songKeys: [:])
        let topArtists = PlayHistoryStore.rankedItems(from: monthEntries, category: .artists, limit: 6)
        // 种子只能是库里可播放的歌。候选最多二十几首, 只为它们查一遍,
        // 不为整库建 id 集合、也不复制一份只含可播放歌曲的数组。
        let candidateSeedIDs = topSongs.map(\.id) + recentSongs.map(\.id)
        let wanted = Set(candidateSeedIDs)
        var playableSeedIDs = Set<String>()
        if !wanted.isEmpty {
            for position in 0..<rows.count {
                let id = rows.id(at: position)
                guard wanted.contains(id), rows.isPlayable(at: position), !excludedSongIDs.contains(id) else { continue }
                playableSeedIDs.insert(id)
                if playableSeedIDs.count == wanted.count { break }
            }
        }
        var seenSeedIDs = Set<String>()
        let seedIDs = candidateSeedIDs.filter {
            playableSeedIDs.contains($0) && seenSeedIDs.insert($0).inserted
        }
        return MusicDiscoveryEngine.RecommendationInput(
            songs: songs,
            recentWeekIDs: Set(entries(in: .week).map(\.songID)),
            recentMonthIDs: Set(monthEntries.map(\.songID)),
            topArtists: Set(topArtists.map { MusicDiscoveryEngine.normalized($0.title) }),
            seedIDs: seedIDs,
            now: now,
            libraryRevision: libraryRevision,
            excludedSongIDs: excludedSongIDs
        )
    }
}

extension MusicDiscoveryEngine {
    /// 冷启动打分看的四个原样字段非空。
    struct ColdStartFields {
        let hasCoverArt: Bool
        let hasArtistName: Bool
        let hasAlbumTitle: Bool
        let hasGenre: Bool
    }

    /// 种子在列表里第一次出现、能播的位置。取消时 nil。
    static func seedPositions<Rows: MusicDiscoveryRows>(
        of seedIDs: [String], in rows: Rows, isCancelled: () -> Bool
    ) -> [String: Int]? {
        let seedIDSet = Set(seedIDs)
        var seedPositionByID: [String: Int] = [:]
        if !seedIDSet.isEmpty {
            for position in 0..<rows.count {
                if position.isMultiple(of: 512), isCancelled() { return nil }
                let id = rows.id(at: position)
                guard seedIDSet.contains(id), rows.isPlayable(at: position) else { continue }
                if seedPositionByID[id] == nil { seedPositionByID[id] = position }
                if seedPositionByID.count == seedIDSet.count { break }
            }
        }
        return seedPositionByID
    }

    /// 有种子、整张特征表在手时的每日推荐候选(位置在 `index` 里,`rows` 与它同一份列表)。
    static func indexRecommendations<Rows: MusicDiscoveryRows>(
        index: FeatureIndex, seedPositions: [Int], input: RecommendationInput, rows: Rows, limit: Int,
        isCancelled: @Sendable () -> Bool
    ) -> [Candidate] {
        let seeds = seedPositions.map { index.feature(at: $0) }
        var results: [Candidate] = []
        guard scoreRecommendations(in: index, seeds: seeds, offset: 0, input: input,
                                   isCancelled: isCancelled, visit: { results.append($0) }) else { return [] }

        guard !isCancelled() else { return [] }
        guard var ranking = CandidateRanking(results, in: index, limit: limit, isCancelled: isCancelled) else { return [] }
        // 目标最多 4 位艺人, 数够就停。
        let artistCountCap = min(4, max(0, limit))
        var availableArtists = Set<Int64>()
        for position in index.ids.indices {
            if availableArtists.count >= artistCountCap { break }
            guard index.playable[position], !input.recentWeekIDs.contains(index.ids[position]) else { continue }
            availableArtists.insert(index.artistIdentity[position])
        }
        let targetArtistCount = min(artistCountCap, availableArtists.count)
        var ranked: [Candidate] = []
        var rankedIDs = Set<String>()
        var rankedArtists = Set<Int64>()
        while ranked.count < limit || rankedArtists.count < targetArtistCount {
            guard !isCancelled() else { return [] }
            guard let candidate = ranking.next() else { break }
            guard rankedIDs.insert(index.ids[candidate.position]).inserted else { continue }
            ranked.append(candidate)
            rankedArtists.insert(index.artistIdentity[candidate.position])
        }
        if ranked.count < limit || rankedArtists.count < targetArtistCount {
            let excluded = rankedIDs
                .union(input.recentWeekIDs)
                .union(input.excludedSongIDs)
            ranked.append(contentsOf: coldStartCandidates(
                in: rows,
                excluding: excluded,
                limit: max(limit * 2, limit - ranked.count),
                now: input.now,
                isCancelled: isCancelled
            ))
            guard !isCancelled() else { return [] }
            return diversified(ranked, limit: limit, in: index)
        }
        guard !isCancelled() else { return [] }
        var offset = 0
        return diversified(
            limit: limit, in: index,
            artistCount: ranking.artistCount, albumCount: ranking.albumCount,
            isCancelled: isCancelled,
            nextCandidate: {
                if offset < ranked.count {
                    defer { offset += 1 }
                    return ranked[offset]
                }
                return ranking.next()
            }
        )
    }

    /// 每日推荐的最后一步:按分数加每天的扰动排(同分按标题),再按艺人、专辑拉开。
    static func dailyOrder(
        _ results: [MusicDiscoveryResult], now: Date, limit: Int, isCancelled: @Sendable () -> Bool
    ) -> [MusicDiscoveryResult] {
        let ranked = results
            .sorted { lhs, rhs in
                let left = lhs.score + stableDailyNoise(lhs.song.id, now: now) * 8
                let right = rhs.score + stableDailyNoise(rhs.song.id, now: now) * 8
                if left != right { return left > right }
                return lhs.song.title.localizedCompare(rhs.song.title) == .orderedAscending
            }
        guard !isCancelled() else { return [] }
        return diversifiedRecommendations(ranked, limit: limit)
    }

    /// 和种子最像的若干首(位置在 `index` 里),同分按标题、再按先后。
    static func similarCandidates(
        to seed: Song, index: FeatureIndex, recentIDs: Set<String>, excluding excluded: Set<String>, limit: Int
    ) -> [Candidate] {
        guard limit > 0 else { return [] }
        let seedFeature = index.feature(for: seed)
        var results: [Candidate] = []
        for position in index.ids.indices where index.playable[position] {
            guard index.ids[position] != seed.id, !excluded.contains(index.ids[position]) else { continue }
            var match = similarity(between: seedFeature, and: position, in: index)
            guard match.score > 0 else { continue }
            if !recentIDs.contains(index.ids[position]) {
                match.score += 4
                match.reasons.insert(.notRecentlyPlayed)
            }
            results.append(Candidate(position: position, score: match.score, reasons: match.reasons))
        }
        guard var ranking = CandidateRanking(
            results, in: index, limit: limit, orderingByTitle: true, isCancelled: { false }
        ) else { return [] }
        var selected: [Candidate] = []
        while selected.count < limit, let candidate = ranking.next() {
            selected.append(candidate)
        }
        return selected
    }

    /// 歌曲电台按和种子的相似程度(每天一点扰动)排出的前若干首,交给限量去挑(位置在 `index` 里)。
    static func radioCandidates(
        from seed: Song, index: FeatureIndex, recentMonthIDs: Set<String>, excluding excluded: Set<String>,
        limit: Int, now: Date
    ) -> [Candidate] {
        let seedFeature = index.radioSeedFeature(for: seed)
        let day = dailyNoiseDay(now)
        // 限量会挡下一部分,多留几倍再交给限量去挑。
        let keep = (limit - 1) * 4
        var top: [(sortScore: Double, candidate: Candidate)] = []
        top.reserveCapacity(keep + 1)
        for position in index.ids.indices where index.playable[position] {
            let id = index.ids[position]
            // 不喜欢的歌(#193)电台一路都不会走到; 种子本身是点名的, 照放。
            guard id != seed.id, !excluded.contains(id) else { continue }
            var match = similarity(between: seedFeature, and: position, in: index)
            guard match.score > 0 else { continue }
            if !recentMonthIDs.contains(id) {
                match.score += 4
                match.reasons.insert(.notRecentlyPlayed)
            }
            let sortScore = match.score + stableDailyNoise(id, day: day) * 3
            if top.count == keep, sortScore <= top[keep - 1].sortScore { continue }
            var low = 0
            var high = top.count
            while low < high {
                let middle = (low + high) / 2
                if top[middle].sortScore >= sortScore { low = middle + 1 } else { high = middle }
            }
            top.insert((sortScore, Candidate(position: position, score: match.score, reasons: match.reasons)), at: low)
            if top.count > keep { top.removeLast() }
        }
        return top.map(\.candidate)
    }

    /// 电台的出歌:种子在第一首,后面按专辑、艺人限量轮流,相似的不够时用 `fallbacks` 补。
    static func radioQueue(
        seed: Song, ranked: [MusicDiscoveryResult], fallbacks: [MusicDiscoveryResult], excluding excluded: Set<String>,
        limit: Int
    ) -> [MusicDiscoveryResult] {
        let seedResult = MusicDiscoveryResult(song: seed, score: .greatestFiniteMagnitude, reasons: [.libraryPick])
        return [seedResult] + mixed(
            seed: seed,
            sources: [ranked],
            fallback: fallbacks,
            excluding: excluded,
            limit: limit - 1,
            limits: .radio
        )
    }

    static func coldStartCandidates<Rows: MusicDiscoveryRows>(
        in rows: Rows,
        excluding excludedIDs: Set<String>,
        limit: Int,
        now: Date,
        isCancelled: @Sendable () -> Bool = { false }
    ) -> [Candidate] {
        let newReason = ReasonSet([.newToLibrary]), libraryReason = ReasonSet([.libraryPick])
        func scan(_ visit: (Candidate) -> Void) -> Bool {
            for position in 0..<rows.count {
                if position.isMultiple(of: 128), isCancelled() { return false }
                guard rows.isPlayable(at: position) else { continue }
                let id = rows.id(at: position)
                guard !excludedIDs.contains(id) else { continue }
                let age = now.timeIntervalSince(rows.dateAdded(at: position))
                let fields = rows.coldStartFields(at: position)
                var score = fields.hasCoverArt ? 12.0 : 0.0
                score += max(0, 10 - age / (7 * 24 * 60 * 60))
                if fields.hasArtistName { score += 3 }
                if fields.hasAlbumTitle { score += 3 }
                if fields.hasGenre { score += 2 }
                score += stableNoise(id)
                visit(Candidate(position: position, score: score,
                                reasons: age <= 30 * 24 * 60 * 60 ? newReason : libraryReason))
            }
            return !isCancelled()
        }
        return rankedCandidates(in: rows, limit: limit, isCancelled: isCancelled, scan: scan)
    }

    static func rankedCandidates<Rows: MusicDiscoveryRows>(
        in rows: Rows, limit: Int, personalized: RecommendationInput? = nil, isCancelled: @Sendable () -> Bool,
        scan: (_ visit: (Candidate) -> Void) -> Bool
    ) -> [Candidate] {
        func precedes(_ lhs: Candidate, _ rhs: Candidate) -> Bool {
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            let left = rows.dateAdded(at: lhs.position), right = rows.dateAdded(at: rhs.position)
            return left != right ? left > right : lhs.position < rhs.position
        }
        var artists = Set<Rows.ArtistKey>(), albums = Set<Rows.AlbumKey>()
        func select(_ ordered: [Candidate], truncated: Bool, includesFallbacks: Bool = false) -> [Candidate] {
            var iterator = ordered.makeIterator()
            return diversified(limit: limit, idAt: { rows.id(at: $0) }, groupsAt: { position in
                let artist = rows.artistKey(at: position)
                return (artist, rows.albumKey(at: position, artist: artist))
            }, artistCount: includesFallbacks ? nil : artists.count, albumCount: includesFallbacks ? nil : albums.count,
               truncated: truncated,
               isCancelled: isCancelled, nextCandidate: { iterator.next() })
        }

        // If the strongest rows fill each diversity pass to its global capacity, lower rows cannot change the result.
        // Similarity scores cluster by artist and album, so keep a wider window for personalized rankings.
        let width = personalized == nil ? 4 : 16
        let capacity = limit > rows.count / width ? rows.count : max(64, limit * width)
        var best = TopKBuffer<Candidate>(limit: capacity, by: precedes)
        guard scan({ candidate in
            best.insert(candidate)
            if artists.count < limit || albums.count < limit {
                let artist = rows.artistKey(at: candidate.position)
                if artists.count < limit { artists.insert(artist) }
                if albums.count < limit { albums.insert(rows.albumKey(at: candidate.position, artist: artist)) }
            }
        }) else { return [] }
        let prefix = best.sorted()
        let selected = select(prefix, truncated: best.didDiscard)
        guard !isCancelled() else { return [] }
        var artistTarget = 0
        if let personalized {
            let cap = min(4, limit)
            var eligible = Set<Rows.ArtistKey>()
            for position in 0..<rows.count {
                if position.isMultiple(of: 512), isCancelled() { return [] }
                guard rows.isPlayable(at: position), !personalized.recentWeekIDs.contains(rows.id(at: position)) else { continue }
                eligible.insert(rows.artistKey(at: position))
                if eligible.count == cap { break }
            }
            artistTarget = eligible.count
        }
        if selected.count == limit,
           artistTarget == 0 || Set(selected.map { rows.artistKey(at: $0.position) }).count >= artistTarget {
            return selected
        }
        if !best.didDiscard, personalized == nil { return selected }

        // A concentrated artist or album can hide the next eligible row arbitrarily far down the ranking.
        var ordered = prefix
        if best.didDiscard {
            ordered = []
            guard scan({ ordered.append($0) }) else { return [] }
            ordered.sort(by: precedes)
        }
        guard let personalized else { return select(ordered, truncated: false) }
        var ranked: [Candidate] = []
        var ids = Set<String>(), rankedArtists = Set<Rows.ArtistKey>()
        for (offset, candidate) in ordered.enumerated() {
            if offset.isMultiple(of: 512), isCancelled() { return [] }
            guard ids.insert(rows.id(at: candidate.position)).inserted else { continue }
            ranked.append(candidate)
            rankedArtists.insert(rows.artistKey(at: candidate.position))
            if ranked.count >= limit, rankedArtists.count >= artistTarget { return select(ordered, truncated: false) }
        }
        let excluded = ids.union(personalized.recentWeekIDs).union(personalized.excludedSongIDs)
        ranked += coldStartCandidates(in: rows, excluding: excluded, limit: max(limit * 2, limit - ranked.count),
                                      now: personalized.now, isCancelled: isCancelled)
        return select(ranked, truncated: false, includesFallbacks: true)
    }
}

extension MusicDiscoveryEngine {
    /// 目录那一遍扫的规模:扫过的音乐行数,各种子打分大于零(进得了候选)的行数(规模测试报)。
    struct ContinuationCatalogScan: Sendable {
        var rows = 0
        var positiveBySeed: [Int] = []
    }

    /// 续播的候选(`continuationSongIDs(seeds:songs:…)` 的打分、榜与合并),在一张特征表上:装着模型时是按 `musicSongs`
    /// 建的那张,不在内存里时是曲库目录建的那张(R2:原来那条在目录里流式扫、另写一份打分的路去掉了)。两张表逐列相同,
    /// 所以同样的种子、最近放过的与要跳过的挑出同样的歌、同样的先后。整库没有相像的时在整张表里均匀随机挑。
    static func continuationSongIDs(
        seeds: [Song],
        index: FeatureIndex,
        recentIDs: Set<String>,
        excluding excluded: Set<String>,
        limit: Int,
        scan: ((ContinuationCatalogScan) -> Void)? = nil,
        isCancelled: () -> Bool = { false }
    ) -> [String] {
        guard limit > 0, !seeds.isEmpty else { return [] }
        let keep = limit * 3
        var rankings: [[String]] = []
        var positionByID: [String: Int] = [:]
        var statistics = ContinuationCatalogScan(rows: index.count)
        for seed in seeds {
            guard !isCancelled() else { return [] }
            let seedFeature = index.feature(for: seed)
            var ranking = QueueContinuationPolicy.SeedRanking(seedID: seed.id, keep: keep)
            var positive = 0
            for position in index.ids.indices where index.playable[position] {
                if position.isMultiple(of: 4_096), isCancelled() { return [] }
                let match = similarity(between: seedFeature, and: position, in: index)
                guard match.score > 0 else { continue }
                positive += 1
                let jitter = ranking.jitter(at: position)
                guard ranking.mayEnter(matchScore: match.score, jitter: jitter) else { continue }
                ranking.offer(
                    id: index.ids[position], matchScore: match.score, jitter: jitter, position: position,
                    recentIDs: recentIDs, excluded: excluded
                )
            }
            statistics.positiveBySeed.append(positive)
            rankings.append(ranking.entries.map { entry in
                let id = index.ids[entry.position]
                positionByID[id] = entry.position
                return id
            })
        }
        scan?(statistics)
        var merged = QueueContinuationPolicy.merge(
            rankedBySeed: rankings,
            excluding: excluded,
            limit: limit,
            groupLimits: [
                .init(maximum: 3, key: { id in positionByID[id].map { String(index.albumIdentity[$0]) } }),
                .init(maximum: 5, key: { id in positionByID[id].map { String(index.artistIdentity[$0]) } }),
            ]
        )
        // A library with nothing alike (no tags at all) still keeps playing.
        if merged.count < limit {
            var taken = excluded.union(merged)
            for seed in seeds { taken.insert(seed.id) }
            var attempts = 0
            while merged.count < limit, attempts < limit * 20, !index.ids.isEmpty {
                attempts += 1
                let position = Int.random(in: index.ids.indices)
                guard index.playable[position] else { continue }
                let id = index.ids[position]
                if taken.insert(id).inserted { merged.append(id) }
            }
        }
        return merged
    }

    /// 同上,在目录的一个版本(`read`)里现建一张特征表再挑(与装着模型时对同一份音乐列表挑的相同;测试与规模测试用 ——
    /// 播放器用的是 `continuationSongIDsAnswer`,表在手、或从落盘的文件映射回来时不再整库建)。
    static func continuationSongIDsFromTheCatalog(
        seeds: [Song],
        read: LibraryCatalogVersionRead,
        recentIDs: Set<String>,
        excluding excluded: Set<String>,
        limit: Int,
        scan: ((ContinuationCatalogScan) -> Void)? = nil,
        isCancelled: () -> Bool = { false }
    ) throws -> [String] {
        guard limit > 0, !seeds.isEmpty,
              let columns = try read.discoveryFeatureColumns(isCancelled: isCancelled) else { return [] }
        return continuationSongIDs(
            seeds: seeds, index: try columns.makeTable(), recentIDs: recentIDs, excluding: excluded, limit: limit,
            scan: scan, isCancelled: isCancelled
        )
    }
}
