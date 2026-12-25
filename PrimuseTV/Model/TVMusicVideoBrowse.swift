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

extension TVMusicVideoBrowse {
    func releaseCaches() {
        classifications = nil
        songIDsCache = nil
        classifiedKey = nil
    }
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

    /// 在主线程外读取 MV 列表(按添加时间降序)并写入缓存,不在主线程同步扫目录。
    @discardableResult
    func prepareMusicVideoSongIDs() async -> [String] {
        let revision = library.musicVideoContentRevision &+ (library.catalogHost?.revisions.songs ?? 0)
        if let cache = musicVideoBrowse.songIDsCache, cache.revision == revision {
            return cache.ids
        }
        guard let reader = library.readableCatalogReader else {
            return musicVideoSongIDs
        }
        do {
            let ids = try await reader.musicVideoSongIDsByDateAdded()
            guard !Task.isCancelled else { return musicVideoBrowse.songIDsCache?.ids ?? [] }
            let currentRevision = library.musicVideoContentRevision &+ (library.catalogHost?.revisions.songs ?? 0)
            if currentRevision == revision {
                musicVideoBrowse.songIDsCache = (revision, ids)
                libraryContentRevision &+= 1
            }
            return ids
        } catch {
            plog("TV music videos: id load failed (\(error))")
            return musicVideoBrowse.songIDsCache?.ids ?? []
        }
    }

    /// 在主线程外把 MV 归类并同步补齐 MV 排序 ID 列表。目录没变过就用上次那一份。
    func classifyMusicVideos() async {
        guard let key = musicVideoClassificationKey, key != musicVideoBrowse.classifiedKey,
              let reader = library.readableCatalogReader else { return }
        if musicVideoBrowse.classifications != nil {
            // 扫描、补读连着改目录的时候等一会儿再算。
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
        }
        let mvRevision = library.musicVideoContentRevision &+ (library.catalogHost?.revisions.songs ?? 0)
        do {
            let (found, orderedIDs) = try await reader.read { catalog -> ([String: MusicVideoClassification], [String]) in
                let rowids = try catalog.musicVideoRowList().rowids
                let classes = try catalog.musicVideoClassifications(
                    rowids: rowids.prefix(LibraryScale.maxMaterializedRows)
                )
                let ids = try catalog.musicVideoSongIDsByDateAdded()
                return (classes, ids)
            }
            guard !Task.isCancelled else { return }
            musicVideoBrowse.classifications = found
            musicVideoBrowse.classifiedKey = key
            musicVideoBrowse.songIDsCache = (mvRevision, orderedIDs)
        } catch {
            plog("TV music videos: classification failed (\(error))")
        }
    }
}
#endif
