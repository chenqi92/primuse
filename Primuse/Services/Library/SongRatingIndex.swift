import Foundation
import PrimuseKit

/// 打过分的歌各几星。Mac 歌曲表的「评分」列、按评分筛选的智能歌单共用一份。
@MainActor
enum SongRatingIndex {
    /// 评分没变就一直用这一份:整页每次重绘、表格每一格都要问星级,不能每问一次就把全部评分走一遍。
    struct Snapshot {
        fileprivate weak var library: MusicLibrary?
        fileprivate var revision = 0
        fileprivate(set) var stars: [String: Int] = [:]
        /// 服务端条目 → 绑在它上面的几条评分里的胜者。
        fileprivate(set) var byServerTarget: [ServerSongRatingTarget: LibraryReview] = [:]
    }

    private static var snapshot = Snapshot()

    static func current(of library: MusicLibrary) -> Snapshot {
        let revision = library.libraryReviewRevision
        if snapshot.library === library, snapshot.revision == revision { return snapshot }
        var next = Snapshot(library: library, revision: revision)
        // crash-pattern: allow all-ratings-walked-in-a-view 评分的修订号变了才走一遍
        for review in library.libraryReviewsBySubject.values where review.subject.kind == .song {
            if !review.isDeleted, let stars = clamped(review.rating) {
                next.stars[review.subject.entityID] = stars
            }
            if let target = review.serverRatingTarget {
                next.byServerTarget[target] = next.byServerTarget[target].map {
                    LibraryReviewReconciliationPolicy.winner(local: $0, remote: review)
                } ?? review
            }
        }
        snapshot = next
        return next
    }

    nonisolated static func clamped(_ rating: Int?) -> Int? {
        LibraryReviewPreferences.normalizedRating(rating)
    }

    /// 一个音乐源最多看几首歌来认它现在是哪个账号。
    private static let accountProbeLimit = 3

    /// 智能歌单按评分筛选时用的分数:音乐源换过账号后,绑在旧账号上的评分不算,同歌曲页显示的一致。
    static func starsForCurrentAccounts(in library: MusicLibrary) -> [String: Int] {
        let index = current(of: library)
        guard let currentTarget = library.serverRatingTargetProvider, !index.byServerTarget.isEmpty else { return index.stars }
        func boundTarget(_ songID: String) -> ServerSongRatingTarget? {
            library.libraryReviewsBySubject[LibraryReviewSubject.song(songID).storageKey]?.serverRatingTarget
        }
        var accounts: [String: String] = [:]
        var probes: [String: Int] = [:]
        for songID in index.stars.keys {
            guard let sourceID = boundTarget(songID)?.sourceID, accounts[sourceID] == nil,
                  probes[sourceID, default: 0] < accountProbeLimit else { continue }
            probes[sourceID, default: 0] += 1
            accounts[sourceID] = library.unobservedVisibleSong(id: songID).flatMap(currentTarget)?.accountFingerprint
        }
        return index.stars.filter { songID, _ in
            guard let target = boundTarget(songID), let account = accounts[target.sourceID] else { return true }
            return target.accountFingerprint == account
        }
    }
}
