import Foundation
import PrimuseKit

/// 「播放时补上缺失的封面」（设置 › 刮削，默认关）：正在放的歌哪儿都取不到封面时（给系统的封面读出来是空的、
/// 歌曲自己也没记封面），过几秒按专辑名和歌手向已启用的刮削源找一张，存成这首歌的封面。
/// 只存在 App 里，不写回音乐文件或服务器；不动别的字段，不发通知。同一首这次运行里只找一次。
/// 刮削规则里封面设成「跳过」时不找；没有专辑名或歌手的歌不找（只凭歌名找，配错的太多）。
@MainActor
enum PlaybackArtworkAutoFill {
    nonisolated static let enabledKey = "scraping.playbackArtworkAutoFill"
    nonisolated static let enabledByDefault = false
    /// 切到这首之后等这么久再找：连着跳歌时不为每一首都去搜。
    private static let settleDelay: Duration = .seconds(8)
    private static let attemptedLimit = 200
    /// 这次运行里找过的歌（找到没找到都算），最多记 `attemptedLimit` 首。
    private static var attempted: [String] = []
    private static var pending: Task<Void, Never>?

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? enabledByDefault
    }

    /// 播放器读这首的系统封面读出来是空的时候调用。
    static func noteMissingArtwork(for song: Song) {
        guard isEnabled, !attempted.contains(song.id) else { return }
        let file = song.sourceID == AppleMusicLibraryIdentity.sourceID
            ? AppServices.shared.appleMusicLibrary.loadedImportedFilePlaybackURL(for: song) : nil
        guard searchTerms(for: song, isImportedFile: file != nil) != nil else { return }
        pending?.cancel()
        pending = Task { await fill(song, importedFile: file) }
    }

    /// 资料库里的普通流媒体仍由 MusicKit 提供封面，只有已确认的本机导入文件可自动补图。
    static func searchTerms(for song: Song, isImportedFile: Bool = false) -> (album: String, artist: String)? {
        guard (song.coverArtFileName ?? "").isEmpty,
              song.sourceID != AppleMusicLibraryIdentity.sourceID || (isImportedFile && song.coverArtFileName == nil),
              !PodcastPlaybackSong.isEpisode(song),
              !SpokenWordStore.shared.isSpokenWord(song) else { return nil }
        let album = song.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let artist = (song.albumArtistName ?? song.artistName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !album.isEmpty, !artist.isEmpty else { return nil }
        return (album, artist)
    }

    static func acceptsImportedCover(for requested: Song, playing: Song?, stored: Song?) -> Bool {
        guard let playing, let stored, requested.sourceID == AppleMusicLibraryIdentity.sourceID,
              let terms = searchTerms(for: requested, isImportedFile: true) else { return false }
        return [playing, stored].allSatisfy { row in
            guard row.id == requested.id, row.filePath == requested.filePath, row.sourceID == requested.sourceID,
                  row.userMetadataEditedAt == requested.userMetadataEditedAt,
                  let current = searchTerms(for: row, isImportedFile: true) else { return false }
            return current == terms
        }
    }

    private static func fill(_ song: Song, importedFile: URL?) async {
        try? await Task.sleep(for: settleDelay)
        let services = AppServices.shared
        let player = services.playerService
        let imported = importedFile != nil
        guard !Task.isCancelled, isEnabled, player.currentSong?.id == song.id, !player.isLiveRadio,
              !imported || services.appleMusicLibrary.loadedImportedFilePlaybackURL(for: song) == importedFile,
              let terms = searchTerms(for: song, isImportedFile: imported) else { return }
        // 没网、没开封面来源时不记「找过」：联网、开了来源之后再放这首还会找。
        guard !NetworkMonitor.shared.isUnsatisfied,
              ScraperAvailability.hasEnabledSource(for: .cover),
              ScraperSettings.load().fieldRules[.cover].mode != .skip else { return }
        remember(song.id)
        guard let data = await ArtworkFetchService.shared.searchAlbumCover(albumTitle: terms.album, artistName: terms.artist),
              !Task.isCancelled else {
            plog("🎨 PlaybackArtworkAutoFill: no cover found song=\(song.id.prefix(12))")
            return
        }
        let store = MetadataAssetStore.shared
        if imported {
            let cacheKey = AppleMusicLibraryService.importedArtworkCacheKey(songID: song.id)
            guard await store.cachedCoverData(forSongID: cacheKey) == nil, !Task.isCancelled,
                  player.currentSong?.id == song.id else { return }
        }
        // 导入文件按曲库里的明确引用读取。写图期间不能碰用户可能刚选好的歌曲封面镜像。
        guard let reference = await store.storeAttributedCover(data, songID: imported ? nil : song.id, origin: .scraped) else {
            return
        }
        let library = services.musicLibrary
        library.flushPendingAssetReferencePatches()
        let stored = library.storedSong(id: song.id)
        if imported {
            guard !Task.isCancelled, isEnabled, !player.isLiveRadio,
                  ScraperSettings.load().fieldRules[.cover].mode != .skip,
                  services.appleMusicLibrary.cachedMusicKitArtwork(amID: song.filePath) == nil,
                  services.appleMusicLibrary.loadedImportedFilePlaybackURL(for: song) == importedFile,
                  acceptsImportedCover(for: song, playing: player.currentSong, stored: stored) else { return }
        }
        var current = stored ?? song
        // 找的这几秒里别处（手动刮削、扫描）已经给了封面：不盖掉。
        guard (current.coverArtFileName ?? "").isEmpty else { return }
        library.updateAssetReferences(songID: song.id, coverRef: reference)
        if imported { library.flushPendingAssetReferencePatches() }
        CachedArtworkView.invalidateCache(for: song.id)
        current.coverArtFileName = reference
        if player.currentSong?.id == song.id {
            player.syncSongMetadata(current)
            player.forceRefreshNowPlayingArtwork()
        }
        plog("🎨 PlaybackArtworkAutoFill: filled cover song=\(song.id.prefix(12))")
    }

    private static func remember(_ songID: String) {
        attempted.removeAll { $0 == songID }
        attempted.append(songID)
        if attempted.count > attemptedLimit { attempted.removeFirst(attempted.count - attemptedLimit) }
    }
}
