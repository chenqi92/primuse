#if os(tvOS)
import Foundation
import PrimuseKit

/// 电视上可用的内容源、遥控器布局与手机独立。方案的存储格式和宽屏占位沿用共享策略。
enum TVHomeLayout {
    static let storageKey = "primuse.tv.homeFreeform.v1"
    static let feeds: [HomeFreeformDynamicFeedKind] = [
        .recentlyAddedSongs, .recentlyAddedAlbums, .recentlyPlayed, .allPlaylists
    ]
    static let sortOrders: [HomeFreeformSortOrder] = [.recentlyAdded, .title, .artistName, .releaseYear, .random]

    struct Row: Identifiable {
        let blocks: [HomeFreeformBlock]
        var id: String { blocks[0].id }
    }

    static func rows(_ scheme: HomeFreeformScheme) -> [Row] {
        let visible = scheme.blocks.filter(\.isVisible)
        let spans = HomeWideArrangementPolicy.resolvedFullSpans(visible.map {
            HomeWideArrangementPolicy.isFullSpan($0, arrangement: scheme.wideArrangement)
        })
        var rows: [Row] = []
        var index = 0
        while index < visible.count {
            let end = index + (spans[index] || index + 1 >= visible.count || spans[index + 1] ? 1 : 2)
            rows.append(Row(blocks: Array(visible[index..<end])))
            index = end
        }
        return rows
    }

    static func moveVisible(_ id: String, by offset: Int, in scheme: inout HomeFreeformScheme) {
        var ids = scheme.blocks.filter(\.isVisible).map(\.id)
        guard let index = ids.firstIndex(of: id), ids.indices.contains(index + offset) else { return }
        ids.swapAt(index, index + offset)
        scheme.reorderVisibleBlocks(ids)
    }

    static func block(title: String, icon: String, source: HomeFreeformBlockSource) -> HomeFreeformBlock {
        let style = HomeFreeformPolicy.defaultStyle(for: source)
        return HomeFreeformBlock(
            title: title, iconName: icon, tintHex: HomeFreeformLibrarySuggestionPolicy.tintHex(for: title),
            displayStyle: style, itemLimit: HomeFreeformPolicy.defaultItemLimit(for: style),
            rowCount: HomeFreeformPolicy.defaultRows(for: style),
            columnCount: HomeFreeformPolicy.defaultColumns(for: style), source: source
        )
    }

    static func genre(_ genre: LibraryGenre) -> HomeFreeformLibrarySuggestion {
        .init(kind: .genre, value: genre.name, targetID: genre.id, songCount: genre.songCount)
    }

    static func category(_ entry: HomeFreeformCuratedEntry) -> HomeFreeformBlockSource? {
        switch entry.kind {
        case .genre: .genre(genreID: entry.targetID, genreName: entry.title, granularity: .songs)
        case .language: .tagValue(field: .language, value: entry.targetID, granularity: .songs)
        case .decade: .tagValue(field: .decade, value: entry.targetID, granularity: .songs)
        case .mood: .tagValue(field: .mood, value: entry.targetID, granularity: .songs)
        default: nil
        }
    }

    static func granularity(_ source: HomeFreeformBlockSource) -> HomeFreeformContentGranularity? {
        switch source {
        case .genre(_, _, let value), .tagValue(_, _, let value): value
        default: nil
        }
    }

    static func setGranularity(_ value: HomeFreeformContentGranularity, on block: inout HomeFreeformBlock) {
        switch block.source {
        case .genre(let id, let name, _): block.source = .genre(genreID: id, genreName: name, granularity: value)
        case .tagValue(let field, let name, _): block.source = .tagValue(field: field, value: name, granularity: value)
        default: return
        }
        setStyle(HomeFreeformPolicy.defaultStyle(for: block.source), on: &block)
    }

    static func setStyle(_ style: HomeFreeformDisplayStyle, on block: inout HomeFreeformBlock) {
        block.displayStyle = style
        block.itemLimit = HomeFreeformPolicy.defaultItemLimit(for: style)
        block.rowCount = HomeFreeformPolicy.defaultRows(for: style)
        block.columnCount = HomeFreeformPolicy.defaultColumns(for: style)
    }
}

struct TVHomeDimensions: Sendable {
    let genres: [LibraryGenre]
    let tags: LibraryFreeformDimensionsSnapshot

    static func read(_ reader: LibraryCatalogReader) async throws -> Self {
        try await reader.read { catalog in
            try Self(genres: catalog.genres(), tags: catalog.freeformDimensionsSnapshot())
        }
    }

    var starter: [HomeFreeformBlock] {
        var choices = HomeFreeformLibrarySuggestionPolicy.suggestions(
            languages: tags.languages, genres: genres, decades: tags.decades
        )
        if choices.isEmpty {
            choices = genres.prefix(2).map(TVHomeLayout.genre)
            if let decade = tags.decades.first {
                choices.append(.init(kind: .decade, value: decade.value, songCount: decade.songCount))
            }
        }
        return HomeFreeformLibrarySuggestionPolicy.makeStarterBlocks(
            suggestions: choices, categoriesTitle: TVDiscoveryText.string("home_freeform_library_categories_title"),
            recentlyPlayedTitle: TVDiscoveryText.string(HomeFreeformDynamicFeedKind.recentlyPlayed.titleKey),
            recentAlbumsTitle: TVDiscoveryText.string(HomeFreeformDynamicFeedKind.recentlyAddedAlbums.titleKey)
        )
    }
}

enum TVHomeItem: Hashable {
    case song(TVSong)
    case album(TVAlbum)
    case playlist(TVPlaylist)
    case category(HomeFreeformBlockSource, title: String, icon: String, covers: [TVSong] = [])

    var title: String {
        switch self {
        case .song(let song): song.title
        case .album(let album): album.displayTitle
        case .playlist(let list): list.name
        case .category(_, let title, _, _): title
        }
    }

    var subtitle: String {
        switch self {
        case .song(let song): song.artist
        case .album(let album): album.artist
        case .playlist(let list): PMString("ext.tv.songsCount", list.count)
        case .category(.genre, _, _, _): String(localized: "tab_genres")
        case .category(.tagValue(let field, _, _), _, _, _): TVDiscoveryText.string(field.titleKey)
        case .category: TVDiscoveryText.string("home_freeform_open_detail")
        }
    }

    var song: TVSong? {
        if case .song(let song) = self { return song }
        return nil
    }
}

extension TVStore {
    private func homePlaylistIDs(_ playlist: TVPlaylist, limit: Int) async throws -> [String] {
        let ids: [String]?
        switch playlist.kind {
        case .normal, .liked, .disliked: ids = await library.playlistMemberIDsOffTheMain(playlist.id)
        case .smart, .rated: ids = await playlistDetailIDs(playlist)
        }
        guard let ids, let songs = await library.visiblePlaylistPrefix(ids, limit: limit) else {
            throw LibraryCatalogReaderError.unavailable
        }
        return songs
    }

    /// 区块只物化当前样式展示的那一页。进入详情后再读该分类或歌单的其余成员。
    func homeItems(_ block: HomeFreeformBlock, reader: LibraryCatalogReader) async throws -> [TVHomeItem] {
        let limit = HomeFreeformPolicy.clampedItemLimit(block.itemLimit, style: block.displayStyle)
        switch block.source {
        case .genre, .tagValue:
            let level = TVHomeLayout.granularity(block.source)
            if level == .albums {
                let albums = try await reader.read { catalog in
                    try catalog.freeformCategoryAlbums(source: block.source, sort: block.sortOrder, limit: limit)
                }
                return albums.map { .album(albumMapper.map($0)) }
            }
            let songs = try await reader.read { catalog in
                let ids = try catalog.freeformCategorySongIDs(source: block.source, sort: block.sortOrder,
                                                              limit: level == .summaryCard ? 4 : limit)
                return try catalog.songs(ids: ids, scope: .visibleMusic)
            }
            if level == .summaryCard {
                guard !songs.isEmpty else { return [] }
                return [.category(block.source, title: block.title, icon: block.iconName ?? "music.note",
                                  covers: songs.map(songMapper.map))]
            }
            return songs.map { .song(songMapper.map($0)) }
        case .curatedGroup(let entries):
            if block.showsPlaylistSongs, HomeFreeformPlaylistGroupPolicy.isPlaylistGroup(entries) {
                var mix = HomeFreeformPlaylistGroupPolicy.SongMix(limit: limit)
                for entry in HomeFreeformPlaylistGroupPolicy.sanitizedPlaylistEntries(entries) {
                    try Task.checkCancellation()
                    guard let list = playlists.first(where: {
                        $0.id == entry.targetID && ($0.kind == .smart) == (entry.kind == .smartPlaylist)
                    }) else { continue }
                    guard mix.nextLimit > 0 else { break }
                    let members = try await homePlaylistIDs(list, limit: mix.nextLimit)
                    mix.append(members)
                }
                guard let songs = await library.visibleSongsOffTheMain(ids: mix.ids, limit: limit) else {
                    throw LibraryCatalogReaderError.unavailable
                }
                return songs.map { .song(songMapper.map($0)) }
            }
            var resolved: [TVHomeItem] = []
            for entry in entries {
                guard resolved.count < limit else { break }
                switch entry.kind {
                case .playlist:
                    if let list = playlists.first(where: { $0.id == entry.targetID && $0.kind != .smart }) {
                        resolved.append(.playlist(list))
                    }
                case .smartPlaylist:
                    if let list = playlists.first(where: { $0.id == entry.targetID && $0.kind == .smart }) {
                        resolved.append(.playlist(list))
                    }
                default:
                    if let source = TVHomeLayout.category(entry) {
                        resolved.append(.category(source, title: entry.title, icon: entry.symbolName ?? "music.note"))
                    }
                }
            }
            return resolved
        case .playlist(let id, _), .smartPlaylist(let id, _, _):
            guard let playlist = playlists.first(where: { $0.id == id }) else { return [] }
            if block.displayStyle == .editorial { return [.playlist(playlist)] }
            let members = try await homePlaylistIDs(playlist, limit: limit)
            guard let songs = await library.visibleSongsOffTheMain(ids: members, limit: limit) else {
                throw LibraryCatalogReaderError.unavailable
            }
            return songs.map { .song(songMapper.map($0)) }
        case .dynamicFeed(.allPlaylists):
            return playlists.prefix(limit).map(TVHomeItem.playlist)
        case .dynamicFeed(.recentlyPlayed):
            return recentlyPlayed.prefix(limit).map(TVHomeItem.song)
        case .dynamicFeed(.recentlyAddedSongs):
            let songs = try await reader.read { catalog in
                let rows = try catalog.newestSongRowList(.visibleMusic, limit: limit)
                return try catalog.songs(rowids: rows.rowids)
            }
            return songs.map { .song(songMapper.map($0)) }
        default:
            return []
        }
    }
}
#endif
