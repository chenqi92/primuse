import Foundation
import PrimuseKit

extension LibrarySnapshotSync {
    /// 快照的小状态(歌单成员与置顶、同步基线、最近播放、评分、章节、封面引用)里的歌曲 id 换成这台设备的写法。
    /// 歌自己的那一行由安装时逐页换;这里不碰等待匹配的条目,它们等的是第三台设备的歌。
    nonisolated static func renameSongIDs(
        in head: inout MusicLibrary.Snapshot,
        _ replacements: [String: String],
        assetStore: MetadataAssetStore = .shared
    ) {
        guard !replacements.isEmpty else { return }
        func renamed(_ ids: [String]) -> [String] {
            var seen = Set<String>()
            return ids.compactMap { old in
                let id = replacements[old] ?? old
                return seen.insert(id).inserted ? id : nil
            }
        }
        for index in head.playlists.indices where !head.playlists[index].pinnedSongIDs.isEmpty {
            head.playlists[index].pinnedSongIDs = renamed(head.playlists[index].pinnedSongIDs)
        }
        head.playlistSongIDs = head.playlistSongIDs?.mapValues(renamed)
        head.playlistSyncBaseSongIDs = head.playlistSyncBaseSongIDs?.mapValues(renamed)
        head.recentPlaybackSongIDs = head.recentPlaybackSongIDs.map(renamed)
        // 同一首歌两个 id 下各有一份评分时两份都留着,合并与载入都按 `LibraryReviewReconciliationPolicy` 取一份。
        head.libraryReviews = head.libraryReviews?.map { review in
            guard review.subject.kind == .song, let id = replacements[review.subject.entityID] else { return review }
            return review.moved(to: .song(id))
        }
        if let chapters = head.generatedChapters {
            head.generatedChapters = SpokenChapterRecord.merge([], chapters.map { record in
                guard let id = replacements[record.id] else { return record }
                var record = record
                record.id = id
                return record
            })
        }
        // 封面按歌曲 id 的摘要命名,换了 id 就要有新名字,否则装快照时认不出它是哪首歌的。
        if var references = head.artworkCacheReferences, !references.isEmpty {
            for (old, id) in replacements {
                guard let contentID = references[assetStore.expectedCoverFileName(for: old)] else { continue }
                let name = assetStore.expectedCoverFileName(for: id)
                if references[name] == nil { references[name] = contentID }
            }
            head.artworkCacheReferences = references
        }
    }
}

extension LibraryReview {
    /// 同一份评分评论改挂到另一个对象上(歌曲 id 换了),时间与来源照旧。
    func moved(to subject: LibraryReviewSubject) -> LibraryReview {
        LibraryReview(
            subject: subject, rating: rating, comment: comment,
            updatedAt: updatedAt, deletedAt: deletedAt,
            ratingModifiedAt: ratingModifiedAt, commentModifiedAt: commentModifiedAt,
            serverRatingTarget: serverRatingTarget, ratingFromServer: ratingFromServer
        )
    }
}
