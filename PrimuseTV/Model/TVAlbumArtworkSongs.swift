#if os(tvOS)
import Foundation
import PrimuseKit

/// 专辑卡片「借哪一首歌的封面」,行在主线程外读。
///
/// 卡片(`TVArtworkView`)在 `body` 里从备忘(`ArtworkSongResolutionMemo`)取借的那首;备忘里没有就在主线程上从目录取整张
/// 专辑来比(`scopedPreferredArtworkSong(forAlbumID:)`),借的那首读不出封面时再整张取一遍挑另一首(`scopedAlternateArtworkSong`)。
/// 冷启动首页一屏卡片各取一遍,都排在主线程上。这里两样都先在主线程外读行:
/// - `Seed`:首页各排的专辑在主线程外读的时候顺带读这些专辑的行,落地时在主线程上比好、记进备忘,卡片第一次画出来就命中;
/// - `alternate`:另一首在卡片的取图任务里等主线程外读好的行。
/// 比的是同一组歌(目录里这张专辑的行,套上待写登记、停用源、本机移除与排队的字段改动,同 `songsOutsideTheModel(forAlbum:)`)、
/// 同一个先后(`artworkFallbackPrecedes`),挑出来的与同步那一路一样。
enum TVAlbumArtworkSongs {}

extension TVAlbumArtworkSongs {
    /// 读之前在主线程上记下的:待写登记的快照(同步那一路也是先取快照再读行),曲库此刻的歌曲代与封面令牌的两个推进源。
    /// 读的途中这几样变了(曲库动过)就不记,卡片照旧自己算。目录这条路此刻答不了时没有(同步那一路这时问的是别处)。
    @MainActor
    struct Seed {
        let pending: [String: LibrarySongOverlay.Lookup]
        let generation: UInt64
        let lookupRevision: Int
        let replacement: UUID

        init?(library: MusicLibrary) {
            guard let lookup = library.rangeLookupOutsideTheModel else { return nil }
            pending = lookup.pendingWrites.pendingLookups()
            generation = library.songMutationGenerationForMaintenance
            lookupRevision = library.albumArtworkLookupRevision
            replacement = library.songReplacementToken
        }

        /// 读完回到主线程:曲库在读的途中没动过,才把每张专辑借的那首记进备忘(备忘里这一版已经记着的不动)。
        /// 返回记了没有(曲库动过、目录这条路答不了时没记)。
        @discardableResult
        func plant(
            _ rows: [String: [Song]], library: MusicLibrary, memo: ArtworkSongResolutionMemo = .shared
        ) -> Bool {
            guard library.rangeLookupOutsideTheModel != nil,
                  library.songMutationGenerationForMaintenance == generation,
                  library.albumArtworkLookupRevision == lookupRevision,
                  library.songReplacementToken == replacement else { return false }
            for (albumID, albumRows) in rows {
                let current = library.currentSongs(fromRows: albumRows, pending: pending) { $0.albumID == albumID }
                // 有行换成了待写登记里更新的内容时,同步那一路按曲序重排一次再比;这里一样。
                let songs = current.replacedAny ? AlbumTrackOrder.sorted(current.songs) : current.songs
                let preferred = MusicLibrary.preferredArtworkSong(among: songs)
                let key = MusicLibrary.ArtworkLookupKey.album(albumID)
                _ = memo.song(
                    for: key, revision: library.artworkLookupToken(for: key).revision,
                    generation: generation, library: library
                ) { preferred }
            }
            return true
        }
    }

    /// 在目录读里调用:这几张专辑在目录里的行,每张同 `songsOutsideTheModel(forAlbum:)` 读的那一份(至多
    /// `LibraryScale.maxMaterializedRows` 行;不多的经行缓存读,接着按 id 问这几首时不再碰目录)。
    /// 几张合起来也不超过物化上限:放不下的那张不读,它的卡片照旧自己算。
    static func rows(
        albumIDs: [String], in catalog: LibraryCatalog, rowCache: LibraryRowCache
    ) throws -> [String: [Song]] {
        var rows: [String: [Song]] = [:]
        var budget = LibraryScale.maxMaterializedRows
        for albumID in albumIDs where rows[albumID] == nil {
            let rowids = try catalog.albumSongRowList(albumID: albumID).rowids.prefix(LibraryScale.maxMaterializedRows)
            guard rowids.count <= budget else { continue }
            budget -= rowids.count
            rows[albumID] = try rowids.count <= rowCache.capacity / 4
                ? rowCache.songs(forRowids: rowids, in: catalog).compactMap { $0 }
                : catalog.songs(rowids: rowids)
        }
        return rows
    }

    /// 借的那首读不出封面后换的那首:同 `scopedAlternateArtworkSong(forAlbumID:excludingSongIDs:excludingReferences:)`,
    /// 只是整张专辑的行在主线程外读(`albumSongsOffTheMain`,同一组歌、同一个先后)。目录此刻答不了时没有
    /// (同步那一路这时也取不出歌)。
    @MainActor
    static func alternate(
        forAlbumID albumID: String, after attempts: ArtworkFallbackAttempts, in library: MusicLibrary
    ) async -> Song? {
        guard let songs = await library.albumSongsOffTheMain(albumID) else { return nil }
        return MusicLibrary.alternateArtworkSong(
            among: songs, excludingSongIDs: attempts.songIDs, excludingReferences: attempts.references
        )
    }

    /// 主线程同步读取已解析好的借歌备忘(只读缓存、不触碰目录)，让已入备忘的卡片首帧即能匹配歌曲与缓存。
    @MainActor
    static func cachedPreferredSongResolution(
        forAlbumID albumID: String, in library: MusicLibrary
    ) -> ArtworkSongResolutionMemo.Resolution {
        guard !albumID.isEmpty else { return .unavailable }
        let key = MusicLibrary.ArtworkLookupKey.album(albumID)
        let revision = library.artworkLookupToken(for: key).revision
        guard let cached = ArtworkSongResolutionMemo.shared.cachedSong(for: key, revision: revision, library: library) else {
            return .unavailable
        }
        return .resolved(cached)
    }

    /// 静态网格卡片优先对齐 480px 缩略图档位，命中已缓存的 1536px 或 480px 源封面；详情页等动态大图保留目标像素档位。
    nonisolated static func targetPixels(
        pagePixels: Int?, role: ArtworkPresentationRole, maxPixels: Int
    ) -> Int {
        if let pagePixels { return pagePixels }
        if role != .animatedHero, maxPixels <= 960 {
            return min(SubsonicArtworkPolicy.thumbnailPixels, maxPixels)
        }
        return maxPixels
    }
}
#endif
