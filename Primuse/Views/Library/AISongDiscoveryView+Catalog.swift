import Foundation
import PrimuseKit

/// `AISongDiscoveryView` 在主线程外基于 `LibraryCatalog` 构建风格候选、口味画像与「曲库已有过滤」(U13)。
///
/// - 风格候选(`genreChoices`):被动读取,模型不在内存里时流式读目录;目录答不了或读失败时返回 nil,页面保留已有选项、不占用模型。
/// - 口味画像(`tasteProfile`)与结果去重(`filterOwnedSuggestions`):用户点「推荐」触发的显式动作。目录拿不到、或者流式读到一半失败
///   (包括 AI 返回结果后做去重那一步目录读失败)时都会退回一次 `.userAction` 占用把模型装回来算;占用也答不了时返回 nil,
///   页面报暂时不可用(`.failed(.unavailable)`),绝不把读失败当成「推荐的歌库里全有了」。
extension AISongDiscoveryView {
    struct TasteInput: Equatable {
        let taste: SongDiscoveryTaste
        let ownedSamples: [SongDiscoveryPair]
    }

    /// 被动的风格候选列表(至多 10 个)。nil 表示目录答不了:不装模型、不清掉已有选择。
    @MainActor
    static func genreChoices(in library: MusicLibrary) async -> [String]? {
        guard let songs = await SongDiscoveryLibraryRows.current(
            library, holdingWhenTheCatalogCannotAnswer: false
        ) else { return nil }
        return await Task.detached(priority: .utility) { () -> [String]? in
            var accumulator = SongDiscoveryTasteAccumulator()
            let complete = songs.forEach(isCancelled: { Task.isCancelled }) { _, _, _, genre, _ in
                accumulator.add(title: "", artist: nil, genre: genre, year: nil, isLiked: false)
            }
            return complete ? accumulator.taste(maxGenres: 10).genres.map(\.name) : nil
        }.value
    }

    /// 显式推荐请求所需的口味画像与需要避开的已有歌曲样本。
    @MainActor
    static func tasteProfile(
        in library: MusicLibrary,
        focusGenre: String?,
        ignoredArtistNames: [String],
        holdTimeout: Duration = SongModelArrayRead.defaultTimeout
    ) async -> (input: TasteInput, rows: SongDiscoveryLibraryRows)? {
        let likedIDs = Set(library.songIDs(forPlaylist: MusicLibrary.likedSongsPlaylistID))
        guard let initialRows = await SongDiscoveryLibraryRows.current(
            library,
            holdingWhenTheCatalogCannotAnswer: true,
            holdTimeout: holdTimeout
        ) else {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        if let built = await computeTaste(
            from: initialRows, focusGenre: focusGenre, ignoredArtistNames: ignoredArtistNames, likedIDs: likedIDs
        ) {
            return (built, initialRows)
        }
        guard !Task.isCancelled else { return nil }
        if case .catalog = initialRows,
           let fallback = await SongDiscoveryLibraryRows.fallbackMemoryRows(library, timeout: holdTimeout),
           let built = await computeTaste(
               from: fallback, focusGenre: focusGenre, ignoredArtistNames: ignoredArtistNames, likedIDs: likedIDs
           ) {
            return (built, fallback)
        }
        return nil
    }

    /// 筛掉曲库里已有的歌曲。nil 表示目录读失败且占用模型也未就绪(调用方报暂时不可用,不当成「全部已有」)。
    @MainActor
    static func filterOwnedSuggestions(
        _ suggestions: [SongDiscoverySuggestion],
        using initialRows: SongDiscoveryLibraryRows,
        in library: MusicLibrary,
        holdTimeout: Duration = SongModelArrayRead.defaultTimeout
    ) async -> [SongDiscoverySuggestion]? {
        if let filtered = await filterSuggestionsOffMain(suggestions, using: initialRows) {
            return filtered
        }
        guard !Task.isCancelled else { return nil }
        if case .catalog = initialRows,
           let fallback = await SongDiscoveryLibraryRows.fallbackMemoryRows(library, timeout: holdTimeout) {
            return await filterSuggestionsOffMain(suggestions, using: fallback)
        }
        return nil
    }

    private static func computeTaste(
        from rows: SongDiscoveryLibraryRows,
        focusGenre: String?,
        ignoredArtistNames: [String],
        likedIDs: Set<String>
    ) async -> TasteInput? {
        await Task.detached(priority: .userInitiated) { () -> TasteInput? in
            var accumulator = SongDiscoveryTasteAccumulator(focusGenre: focusGenre, ignoredArtistNames: ignoredArtistNames)
            let complete = rows.forEach(isCancelled: { Task.isCancelled }) { id, title, artist, genre, year in
                accumulator.add(
                    title: title, artist: artist, genre: genre, year: year, isLiked: likedIDs.contains(id)
                )
            }
            guard complete else { return nil }
            return TasteInput(taste: accumulator.taste(), ownedSamples: accumulator.ownedSamples(limit: 50))
        }.value
    }

    private static func filterSuggestionsOffMain(
        _ suggestions: [SongDiscoverySuggestion],
        using rows: SongDiscoveryLibraryRows
    ) async -> [SongDiscoverySuggestion]? {
        await Task.detached(priority: .userInitiated) { () -> [SongDiscoverySuggestion]? in
            var matcher = SongDiscoveryLibraryMatcher(suggestions: suggestions)
            if !matcher.isEmpty {
                let complete = rows.forEach(isCancelled: { Task.isCancelled }) { _, title, artist, _, _ in
                    matcher.consider(title: title, artist: artist)
                }
                guard complete else { return nil }
            }
            return matcher.filtered(suggestions)
        }.value
    }
}
