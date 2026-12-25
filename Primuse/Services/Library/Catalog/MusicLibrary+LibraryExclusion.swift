import Foundation
import PrimuseKit

// MARK: - 标成「不放进资料库」的文件夹

/// 文件夹标成「不放进资料库」之后,里面的歌在目录里照旧有行(类别记成 `excluded`),只是哪里都不列:各个列表按目录的可见范围
/// 查,按 id 取来、已经在手上的歌过 `songVisibility` 这一道,两边同一个答案。歌单成员、喜欢、播放记录都不动,改回来就都回来。
extension MusicLibrary {
    /// 此刻哪些歌看得见:源没停用、文件夹没标成「不放进资料库」。成批判的先取一份,可以带到主线程外。
    var songVisibility: LibrarySongVisibility {
        LibrarySongVisibility(disabledSourceIDs: preparingDisabledSourceIDs ?? disabledSourceIDs, exclusions: shownExclusions)
    }

    /// 目录此刻是按哪些「不放进资料库」的标签列歌的(标签刚改、还没判完时是改之前那一份);没有这种标签时 nil。
    /// 曲库发布之前按手上的标签答:目录上次就是照它分的。
    var shownExclusions: SpokenWordFolderRules? {
        if let catalogHost, !isPreparing { return catalogHost.mirror.shownExclusions }
        let classification = isPreparing ? SpokenWordStore.shared.classificationSnapshot : visibleContentClassification
        return classification.folderRules.hasExclusions ? classification.folderRules : nil
    }

    /// 主线程外按 `asked` 筛着读出来的那些行,回到主线程时还看得见的。读的途中停用了一个源、换了「不放进资料库」的标签才再筛一遍;
    /// 没换过就原样给,不在主线程上把几千行再问一遍。
    func stillVisible(_ rows: [Song?], asked: LibrarySongVisibility) -> [Song] {
        let current = songVisibility
        guard current != asked else { return rows.compactMap { $0 } }
        return rows.compactMap { $0.flatMap { current.shows($0) ? $0 : nil } }
    }

    /// 续接播放队列时按 id 取的歌:同 `unobservedVisibleSong(id:)`;`keepsExcluded` 时标成「不放进资料库」的也给
    /// (从音乐源的文件页点的那条队列,见 `AudioPlayerService.playsOnlyExcludedSongs`)。
    func queueableSong(id: String, keepsExcluded: Bool) -> Song? {
        guard keepsExcluded else { return unobservedVisibleSong(id: id) }
        return storedSong(id: id).flatMap { disabledPlaybackSourceIDs.contains($0.sourceID) ? nil : $0 }
    }

    /// 各源里标成「不放进资料库」的歌数(停用的源也照数);没有这种标签时不读目录。每源歌数账本可信时答账本,不然只读这几行。
    func excludedSongCountsBySourceID() -> [String: Int] {
        if let counts = ledgerExcludedSongCounts() { return counts }
        guard shownExclusions != nil, let catalog = catalogHost?.mirror.readableCatalog else { return [:] }
        return (try? catalog.excludedSongCountsBySource()) ?? [:]
    }

    /// 目录换了一份「不放进资料库」的标签之后(标签判完,歌刚藏起来或刚回来):按 id 判看不看得见的几份缓存(歌单首数、藏起的
    /// 歌单、喜欢)作废,等着认领的占位再配一遍,补读标签的剩余数重数。列表跟着目录的变化自己重查。每次目录变化问一次,
    /// 没换过就什么都不做。
    func refreshIfShownExclusionsChanged() {
        guard let catalogHost else { return }
        let current = shownExclusions?.fingerprint ?? ""
        let previous = catalogHost.seenExclusions
        catalogHost.seenExclusions = current
        guard let previous, previous != current else { return }
        resetDisabledSourceCaches()
        songMutationGeneration &+= 1
        catalogCollectionLookups = CatalogCollectionLookups()
        playlistCollectionRevision &+= 1
        spotlightIndexRevision &+= 1
        noteSongVisibilityChanged(inSources: nil)
        invalidateSearchCaches()
        schedulePlaylistPendingResolution()
        scheduleCarriedMarksResolution()
    }

    /// 一片歌看得见、看不见换了(停用的源、「不放进资料库」的标签):记着版本号的各处重新问一遍。`sourceIDs` 为 nil:哪个源都可能。
    func noteSongVisibilityChanged(inSources sourceIDs: Set<String>?) {
        visibleCacheGeneration &+= 1
        visibleLookupGeneration &+= 1
        musicSongsRevision &+= 1
        visibleSongIndexGeneration &+= 1
        visibleSongCollectionRevision &+= 1
        visibleAlbumsRevision &+= 1
        albumArtistCreditsRevision &+= 1
        releaseCategoryRevision &+= 1
        releaseCategoryMembershipRevision &+= 1
        albumArtworkLookupRevision &+= 1
        smartPlaylistCatalogMatchRevision &+= 1
        for (sourceID, state) in sourceSongListStates where sourceIDs?.contains(sourceID) ?? true {
            state.publish(replacedIDs: nil, invalidatesSort: true)
        }
    }
}
