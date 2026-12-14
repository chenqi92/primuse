import Foundation

/// 按用户曲库里真实有的语种、流派、年代给出的一条分类建议。
///
/// 取代写死的「国语流行」「粤语歌曲」模板:曲库里没有粤语歌,就不该出现「粤语歌曲」;
/// 曲库里有「民谣」「City Pop」或者自己写的语种标签,就按它原样给出来。
public struct HomeFreeformLibrarySuggestion: Equatable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case language
        case genre
        case decade
    }

    public let kind: Kind
    /// 语种是标签值,年代是整十年(如 "1990"),流派是流派名。
    public let value: String
    /// 流派是流派 id;语种、年代与 `value` 相同。
    public let targetID: String
    public let songCount: Int

    public init(kind: Kind, value: String, targetID: String? = nil, songCount: Int) {
        self.kind = kind
        self.value = value
        self.targetID = targetID ?? value
        self.songCount = songCount
    }

    public var id: String { kind.rawValue + ":" + targetID.lowercased() }

    /// 年代写成「1990s」,与自由区块默认标题一致。
    public var title: String { kind == .decade ? value + "s" : value }

    public var icon: String {
        switch kind {
        case .language: HomeFreeformTagField.language.icon
        case .genre: "guitars"
        case .decade: HomeFreeformTagField.decade.icon
        }
    }

    public var tintHex: String {
        HomeFreeformLibrarySuggestionPolicy.tintHex(for: kind.rawValue + ":" + value)
    }

    public func source(granularity: HomeFreeformContentGranularity = .songs) -> HomeFreeformBlockSource {
        switch kind {
        case .language: .tagValue(field: .language, value: value, granularity: granularity)
        case .decade: .tagValue(field: .decade, value: value, granularity: granularity)
        case .genre: .genre(genreID: targetID, genreName: value, granularity: granularity)
        }
    }

    public func curatedEntry() -> HomeFreeformCuratedEntry {
        let entryKind: HomeFreeformCuratedEntry.Kind = switch kind {
        case .language: .language
        case .genre: .genre
        case .decade: .decade
        }
        return HomeFreeformCuratedEntry(
            kind: entryKind,
            targetID: targetID,
            title: title,
            tintHex: tintHex,
            symbolName: icon
        )
    }

    /// 单独成块:默认按这一类的歌曲排,样式取该样式的默认行数、列数与条目数。
    public func makeBlock(
        style: HomeFreeformDisplayStyle,
        granularity: HomeFreeformContentGranularity = .songs
    ) -> HomeFreeformBlock {
        HomeFreeformBlock(
            title: title,
            iconName: icon,
            tintHex: tintHex,
            displayStyle: style,
            itemLimit: HomeFreeformPolicy.defaultItemLimit(for: style),
            rowCount: HomeFreeformPolicy.defaultRows(for: style),
            columnCount: HomeFreeformPolicy.defaultColumns(for: style),
            sortOrder: .recentlyAdded,
            tapBehavior: .automatic,
            source: source(granularity: granularity)
        )
    }
}

public enum HomeFreeformLibrarySuggestionPolicy {
    /// 一类至少有这么多首歌才值得单开一块。
    public static let minimumSongCount = 5

    /// 建议卡片的强调色。按值取色而不是按名次,同一个语种、流派在哪儿出现都是同一个颜色。
    public static let palette = [
        "E0533C", "2D7DD2", "7B61FF", "E86A92", "3D8B6E", "C97A3E",
        "0096C7", "9B5DE5", "B67B32", "1F9D8B", "C83E37", "5B6C8F",
    ]

    /// 曲库里的语种、流派、年代按歌曲数从多到少,三类轮流取,凑出 `limit` 条。
    ///
    /// 与某个语种同名的流派(有人把「粤语」写进流派)只留语种那一条;空名字、歌太少的不要。
    public static func suggestions(
        languages: [LibraryFreeformTagBucket],
        genres: [LibraryGenre],
        decades: [LibraryFreeformTagBucket],
        limit: Int = 12
    ) -> [HomeFreeformLibrarySuggestion] {
        guard limit > 0 else { return [] }
        var seenValues = Set<String>()

        func admit(_ value: String, count: Int) -> String? {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, count >= minimumSongCount else { return nil }
            guard seenValues.insert(trimmed.lowercased()).inserted else { return nil }
            return trimmed
        }

        let languageList = languages
            .sorted(by: bucketOrder)
            .compactMap { bucket -> HomeFreeformLibrarySuggestion? in
                guard let value = admit(bucket.value, count: bucket.songCount) else { return nil }
                return HomeFreeformLibrarySuggestion(kind: .language, value: value, songCount: bucket.songCount)
            }
        let genreList = genres
            .sorted { $0.songCount != $1.songCount ? $0.songCount > $1.songCount : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .compactMap { genre -> HomeFreeformLibrarySuggestion? in
                guard !genre.id.isEmpty, let value = admit(genre.name, count: genre.songCount) else { return nil }
                return HomeFreeformLibrarySuggestion(kind: .genre, value: value, targetID: genre.id, songCount: genre.songCount)
            }
        let decadeList = decades
            .sorted(by: bucketOrder)
            .compactMap { bucket -> HomeFreeformLibrarySuggestion? in
                guard let decade = Int(bucket.value), (1900...2100).contains(decade), decade % 10 == 0,
                      let value = admit(String(decade), count: bucket.songCount) else { return nil }
                return HomeFreeformLibrarySuggestion(kind: .decade, value: value, songCount: bucket.songCount)
            }

        var result: [HomeFreeformLibrarySuggestion] = []
        var queues = [languageList[...], genreList[...], decadeList[...]]
        while result.count < limit, queues.contains(where: { !$0.isEmpty }) {
            for index in queues.indices where result.count < limit {
                if let next = queues[index].popFirst() {
                    result.append(next)
                }
            }
        }
        return result
    }

    /// 按曲库生成的示例方案:前几类拼成一组块状磁贴,最大的两类各单独成块(小卡片、横向列表),
    /// 再加最近添加的专辑与最近播放。曲库里分不出类时只放后两块。
    public static func makeStarterBlocks(
        suggestions: [HomeFreeformLibrarySuggestion],
        categoriesTitle: String,
        recentlyPlayedTitle: String,
        recentAlbumsTitle: String
    ) -> [HomeFreeformBlock] {
        var blocks: [HomeFreeformBlock] = []

        if suggestions.count >= 2 {
            let entries = suggestions.prefix(4).map { $0.curatedEntry() }
            blocks.append(HomeFreeformBlock(
                title: categoriesTitle,
                iconName: "square.grid.2x2.fill",
                displayStyle: .colorBlocks,
                itemLimit: entries.count,
                columnCount: 2,
                tapBehavior: .openDetail,
                source: .curatedGroup(entries: Array(entries))
            ))
        }

        // 年代放进上面的磁贴就够了,单独成块的挑语种和流派。
        let featured = suggestions.filter { $0.kind != .decade }.prefix(2)
        for (position, suggestion) in featured.enumerated() {
            blocks.append(suggestion.makeBlock(style: position == 0 ? .compactCards : .horizontalList))
        }

        blocks.append(HomeFreeformBlock(
            title: recentAlbumsTitle,
            iconName: HomeFreeformDynamicFeedKind.recentlyAddedAlbums.icon,
            displayStyle: .coverCarousel,
            itemLimit: 10,
            rowCount: 1,
            source: .dynamicFeed(.recentlyAddedAlbums)
        ))

        blocks.append(HomeFreeformBlock(
            title: recentlyPlayedTitle,
            iconName: HomeFreeformDynamicFeedKind.recentlyPlayed.icon,
            displayStyle: .verticalList,
            itemLimit: 5,
            source: .dynamicFeed(.recentlyPlayed)
        ))

        return blocks
    }

    /// 稳定的取色:FNV-1a 散列(不用 `hashValue`,它每次启动都不一样)。
    public static func tintHex(for key: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.lowercased().utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return palette[Int(hash % UInt64(palette.count))]
    }

    private static func bucketOrder(_ lhs: LibraryFreeformTagBucket, _ rhs: LibraryFreeformTagBucket) -> Bool {
        lhs.songCount != rhs.songCount
            ? lhs.songCount > rhs.songCount
            : lhs.value.localizedStandardCompare(rhs.value) == .orderedAscending
    }
}
