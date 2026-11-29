import Foundation
import PrimuseKit

// MARK: - 装着歌曲模型时的 `musicSongs` 就地补丁对齐(R2)

extension MusicLibrary {
    /// 可见缓存里这一首算不算音乐(`prepareVisibleCache` 同口径:不含仅歌单歌曲、有声、播客、环境音)。
    private func isMusicInVisibleCache(
        _ song: Song, genreVerdicts: inout [String: ListeningContentKind]
    ) -> Bool {
        guard !visibleContentClassification.collectionOnlySongIDs.contains(song.id) else { return false }
        return !visibleContentClassification.kind(
            songID: song.id, sourceID: song.sourceID, filePath: song.filePath, genre: song.genre,
            serverLibraryID: song.serverLibraryID, genreVerdicts: &genreVerdicts
        ).isSeparateFromMusic
    }

    /// 整行替换改了流派、路径或服务端库 id,且让某一首跨过了「音乐 ↔ 有声/播客/环境音」分界:稳定成员补丁不再适用,
    /// 调用方退回 `rebuildVisibleCache()` 一次把各分流集合对齐。
    func visibleUpdatesContainMusicSplitChange(_ updates: [(previous: Song, updated: Song)]) -> Bool {
        var verdicts: [String: ListeningContentKind] = [:]
        return updates.contains { previous, updated in
            guard previous.genre != updated.genre
                || previous.filePath != updated.filePath
                || previous.serverLibraryID != updated.serverLibraryID else { return false }
            return isMusicInVisibleCache(previous, genreVerdicts: &verdicts)
                != isMusicInVisibleCache(updated, genreVerdicts: &verdicts)
        }
    }

    private func takeMusicSongsForInPlaceMutation() -> [Song] {
        let reference = musicSongsReference
        musicSongsReference = LibraryArrayReference()
        return reference.value
    }

    private func publishMusicSongs(_ songs: [Song]) {
        let previous = musicSongsReference
        musicSongsReference = LibraryArrayReference(songs)
        musicSongsRevision &+= 1
        LibraryArrayReclaimer.release(previous)
    }

    /// `visibleSongs` 做完 O(改动行) 补丁之后把 `musicSongs` 与 `musicSongsRevision` 一并对齐:
    /// - 混合曲库(`!musicSongsSharesVisibleSongs`,含有声、播客、环境音或仅歌单歌曲):`musicSongs` 是 `visibleSongs`
    ///   的保序子序列,按 `visibleSongIndexByID` 二分定位改动行就地写回并发布,不等整库索引重建(纯改标题本来也不触发重建);
    /// - 纯音乐曲库(`musicSongsSharesVisibleSongs`):可见数组已是最新;`notifiesWhenShared` 为真时通知观察 `musicSongs`
    ///   的视图并推进 `musicSongsRevision`,否则只在推荐特征表读的字段变了时推进 `musicSongsRevision`。
    func patchMusicSongsAfterVisibleUpdates(
        _ updates: [(previous: Song, updated: Song)], notifiesWhenShared: Bool
    ) {
        let nonMusic = nonMusicSongIDs
        let collectionOnly = visibleContentClassification.collectionOnlySongIDs
        let musicUpdates = updates.filter { previous, updated in
            previous != updated && !nonMusic.contains(updated.id) && !collectionOnly.contains(updated.id)
        }
        guard !musicUpdates.isEmpty else { return }
        if musicSongsSharesVisibleSongs {
            if notifiesWhenShared {
                publishMusicSongs([])
                musicSongsPublishedVisibleReference = visibleSongsReference
            } else if musicUpdates.contains(where: { Self.discoveryTableInputsChanged(from: $0.previous, to: $0.updated) }) {
                musicSongsRevision &+= 1
            }
            return
        }
        var patched = takeMusicSongsForInPlaceMutation()
        for (_, updated) in musicUpdates {
            if let index = musicSongPosition(of: updated.id, in: patched) {
                patched[index] = updated
            }
        }
        publishMusicSongs(patched)
    }

    private func musicSongPosition(of id: String, in music: [Song]) -> Int? {
        guard !music.isEmpty else { return nil }
        if let targetVisible = visibleSongIndexByID[id] {
            var low = 0
            var high = min(music.count - 1, targetVisible)
            while low <= high {
                let mid = (low + high) / 2
                let midID = music[mid].id
                if midID == id { return mid }
                guard let midVisible = visibleSongIndexByID[midID] else { break }
                if midVisible < targetVisible {
                    low = mid + 1
                } else {
                    high = mid - 1
                }
            }
        }
        return music.firstIndex(where: { $0.id == id })
    }

    /// 推荐特征表(`DiscoveryFeatureColumns`)读到的字段变没变:字符串按 UTF-8 字节比,浮点数按原始位比。
    private nonisolated static func discoveryTableInputsChanged(from old: Song, to new: Song) -> Bool {
        func same(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.elementsEqual(rhs.utf8) }
        func same(_ lhs: String?, _ rhs: String?) -> Bool {
            switch (lhs, rhs) {
            case (nil, nil): true
            case let (left?, right?): same(left, right)
            default: false
            }
        }
        return !(same(old.id, new.id)
            && same(old.title, new.title)
            && old.dateAdded.timeIntervalSinceReferenceDate.bitPattern == new.dateAdded.timeIntervalSinceReferenceDate.bitPattern
            && old.duration.bitPattern == new.duration.bitPattern
            && same(old.filePath, new.filePath)
            && same(old.sourceID, new.sourceID)
            && old.isPlayable == new.isPlayable
            && (old.coverArtFileName?.isEmpty == false) == (new.coverArtFileName?.isEmpty == false)
            && same(old.albumID, new.albumID)
            && same(old.albumTitle, new.albumTitle)
            && same(old.artistID, new.artistID)
            && same(old.artistName, new.artistName)
            && same(old.genre, new.genre)
            && old.year == new.year)
    }
}
