#if os(tvOS)
import Foundation
import Observation
import PrimuseKit

/// 资料库「MV」页:选中的曲风、地区,和各支 MV 归在哪儿(`LibraryCatalog.musicVideoClassifications`)。
@MainActor
@Observable
final class TVMusicVideoBrowse {
    var filter = MusicVideoFilter()
    /// 按歌曲 id;还没算好、目录读不了时为 nil,页头不给筛选。至多 `LibraryScale.maxMaterializedRows` 支。
    fileprivate(set) var classifications: [String: MusicVideoClassification]?
    /// 全部 MV 的 id,按目录修订号缓存(`TVStore.musicVideoSongIDs`)。
    @ObservationIgnored var songIDsCache: (revision: UInt64, ids: [String])?
    /// 算好的那一份对应的目录修订号。
    @ObservationIgnored fileprivate var classifiedKey: [UInt64]?
}

extension TVStore {
    /// 「MV」页列出的那些:按选中的曲风、地区筛过,新添加的在前。
    var shownMusicVideoSongIDs: [String] {
        let ids = musicVideoSongIDs
        let filter = musicVideoBrowse.filter
        guard filter.isActive, let found = musicVideoBrowse.classifications else { return ids }
        return ids.filter { filter.matches(found[$0] ?? .unclassified) }
    }

    /// 页头两颗筛选菜单里的选项;还没算好时为 nil。
    var musicVideoFilterOptions: MusicVideoFilterOptions? {
        guard let found = musicVideoBrowse.classifications else { return nil }
        return MusicVideoFilterOptions(musicVideoSongIDs.map { found[$0] ?? .unclassified }, filter: musicVideoBrowse.filter)
    }

    /// 歌、音乐源的开关变了就要重算;目录读不了时为 nil。
    var musicVideoClassificationKey: [UInt64]? {
        guard let revisions = library.catalogHost?.revisions, revisions.isReadable else { return nil }
        return [revisions.songs, revisions.membership, revisions.everything]
    }

    /// 在主线程外把 MV 归类。目录没变过就用上次那一份。
    func classifyMusicVideos() async {
        guard let key = musicVideoClassificationKey, key != musicVideoBrowse.classifiedKey,
              let reader = library.readableCatalogReader else { return }
        if musicVideoBrowse.classifications != nil {
            // 扫描、补读连着改目录的时候等一会儿再算。
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
        }
        do {
            let found = try await reader.read { catalog in
                try catalog.musicVideoClassifications(
                    rowids: catalog.musicVideoRowList().rowids.prefix(LibraryScale.maxMaterializedRows)
                )
            }
            guard !Task.isCancelled else { return }
            musicVideoBrowse.classifications = found
            musicVideoBrowse.classifiedKey = key
        } catch {
            plog("TV music videos: classification failed (\(error))")
        }
    }
}
#endif
