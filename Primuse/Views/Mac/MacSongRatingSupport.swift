#if os(macOS)
import AppKit
import PrimuseKit
import SwiftUI

enum MacSongRatingSortOrder: Equatable, Sendable {
    case descending
    case ascending

    var isAscending: Bool { self == .ascending }

    var toggled: MacSongRatingSortOrder {
        self == .descending ? .ascending : .descending
    }
}

/// 目录按评分排序用的轻量键与稀疏分数表：仅比较 `revision` 与 `order`，不持有整库 `[Song]`。
struct MacSongCatalogRatingSort: Equatable, Sendable {
    let revision: Int
    let order: MacSongRatingSortOrder
    /// 传给 `LibraryCatalog.songRowList(playCounts:ascending:scope:)` 的稀疏分数：
    /// 降序为 1...5（高星在前、未评在后），升序为 -5...-1（1 星到 5 星在前、未评 0 在后）。
    let sortScores: [String: Int]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision && lhs.order == rhs.order
    }
}

/// Mac 歌曲表格「评分」列的查找、星号文字与排序,不为此读整库的歌。
enum MacSongRatingLookup {
    nonisolated static func clampedRating(_ value: Int?) -> Int? {
        SongRatingIndex.clamped(value)
    }

    nonisolated static func starText(for rating: Int?) -> String {
        guard let value = clampedRating(rating) else { return "—" }
        return String(repeating: "★", count: value)
    }

    /// 本机评过分的歌各几星:只有评过的,不是整库。
    @MainActor
    static func ratingsByID(in library: MusicLibrary) -> [String: Int] {
        SongRatingIndex.current(of: library).stars
    }

    /// 构造传给目录 `songRowList(playCounts:ascending:scope:)` 的稀疏评分键：
    /// 无论升序还是降序，未评分歌曲始终排在已评分歌曲之后。
    @MainActor
    static func catalogRatingSort(
        in library: MusicLibrary,
        order: MacSongRatingSortOrder
    ) -> MacSongCatalogRatingSort {
        let ratings = ratingsByID(in: library)
        let scores = encodeCatalogSortScores(ratings, order: order)
        return MacSongCatalogRatingSort(
            revision: library.libraryReviewRevision,
            order: order,
            sortScores: scores
        )
    }

    nonisolated static func encodeCatalogSortScores(
        _ ratings: [String: Int],
        order: MacSongRatingSortOrder
    ) -> [String: Int] {
        var scores: [String: Int] = [:]
        scores.reserveCapacity(ratings.count)
        for (id, raw) in ratings {
            guard let rating = clampedRating(raw) else { continue }
            scores[id] = order.isAscending ? (rating - 6) : rating
        }
        return scores
    }

    /// 这首歌几星,和 `MusicLibrary.libraryReview(for:song:)` 说的一样,只是查表,不把全部评分逐条比一遍。
    @MainActor
    static func rating(for song: Song, in library: MusicLibrary) -> Int? {
        let index = SongRatingIndex.current(of: library)
        guard let target = library.serverRatingTargetProvider?(song) else { return index.stars[song.id] }
        // 绑着别的条目(换过账号、线路)的评分不算这首歌现在的;还没绑过的算。
        let own = library.libraryReviewsBySubject[LibraryReviewSubject.song(song.id).storageKey]
        let unbound = own?.serverRatingTarget == nil ? own : nil
        guard let bound = index.byServerTarget[target] else { return stars(of: unbound) }
        return stars(of: unbound.map { LibraryReviewReconciliationPolicy.winner(local: bound, remote: $0) } ?? bound)
    }

    nonisolated private static func stars(of review: LibraryReview?) -> Int? {
        guard let review, !review.isDeleted else { return nil }
        return clampedRating(review.rating)
    }

    /// 内存中按评分排序（已评分按星级排在前、未评分始终在后；可保留置顶项）。
    nonisolated static func sortSongs(
        _ songs: [Song],
        ratings: [String: Int],
        order: MacSongRatingSortOrder,
        pinned: [String] = []
    ) -> [Song] {
        let sorted = songs.sorted { lhs, rhs in
            compare(lhsID: lhs.id, rhsID: rhs.id, ratings: ratings, order: order)
        }
        guard !pinned.isEmpty else { return sorted }
        return PlaylistPinnedSongsPolicy.pinnedFirst(sorted, pinned: pinned, id: \.id)
    }

    nonisolated static func compare(
        lhsID: String,
        rhsID: String,
        ratings: [String: Int],
        order: MacSongRatingSortOrder
    ) -> Bool {
        let lhsRating = clampedRating(ratings[lhsID])
        let rhsRating = clampedRating(ratings[rhsID])
        switch (lhsRating, rhsRating) {
        case let (l?, r?):
            if l != r { return order.isAscending ? l < r : l > r }
            return order.isAscending ? lhsID < rhsID : lhsID > rhsID
        case (.some, nil):
            return true
        case (nil, .some):
            return false
        case (nil, nil):
            return order.isAscending ? lhsID < rhsID : lhsID > rhsID
        }
    }
}

/// 不走目录的那份歌曲列表按评分排好的样子。整页每次重绘都要它:行、评分、升降都没变就不重排。
@MainActor
final class MacSongRatingRowOrder {
    struct Arranged {
        var rows: [SongListRowIdentity] = []
        var ids: [String] = []
        /// 重排一次变一次。都是负数,不和没按评分排时的行版本撞上。
        var revision = 0
    }

    private var source: [SongListRowIdentity] = []
    private var reviewRevision = 0
    private var order: MacSongRatingSortOrder?
    private var arranged = Arranged()

    func arranged(
        _ rows: [SongListRowIdentity], in library: MusicLibrary, order: MacSongRatingSortOrder
    ) -> Arranged {
        let reviewRevision = library.libraryReviewRevision
        if self.order == order, self.reviewRevision == reviewRevision, source == rows { return arranged }
        let ratings = MacSongRatingLookup.ratingsByID(in: library)
        let sorted = rows.sorted { MacSongRatingLookup.compare(lhsID: $0.id, rhsID: $1.id, ratings: ratings, order: order) }
        source = rows
        self.reviewRevision = reviewRevision
        self.order = order
        arranged = Arranged(rows: sorted, ids: sorted.map(\.id), revision: arranged.revision - 1)
        return arranged
    }
}

/// 歌曲表格(专辑、歌单、智能歌单共用的行)里「评分」那一格。只在这一列开着时建,评分变了自己更新。
struct MacSongTableRatingCell: View {
    @Environment(MusicLibrary.self) private var library
    let song: Song

    var body: some View {
        let rating = MacSongRatingLookup.rating(for: song, in: library)
        Text(verbatim: MacSongRatingLookup.starText(for: rating))
            .font(.system(size: rating != nil ? 10.5 : 11.5, design: rating != nil ? .default : .monospaced))
            .foregroundStyle(rating != nil ? Color.orange : PMColor.textFaint)
            .lineLimit(1)
            .accessibilityLabel(rating.map { Text(verbatim: "\($0) / 5") } ?? Text("songs_column_rating"))
    }
}
#endif
