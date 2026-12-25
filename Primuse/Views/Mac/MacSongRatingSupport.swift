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

/// macOS 歌曲表格评分列的轻量查找、星标格式化与排序（按 `libraryReviewRevision` 驱动，零整库 `[Song]` 物化）。
enum MacSongRatingLookup {
    nonisolated static func clampedRating(_ value: Int?) -> Int? {
        guard let value, (1...5).contains(value) else { return nil }
        return value
    }

    nonisolated static func starText(for rating: Int?) -> String {
        guard let value = clampedRating(rating) else { return "—" }
        return String(repeating: "★", count: value)
    }

    /// 仅遍历用户/服务端已评分的 `libraryReviewsBySubject`（按歌曲评分记录规模，非整库 `[Song]`）。
    @MainActor
    static func ratingsByID(in library: MusicLibrary) -> [String: Int] {
        _ = library.libraryReviewRevision
        guard !library.libraryReviewsBySubject.isEmpty else { return [:] }
        var winningByID: [String: LibraryReview] = [:]
        for review in library.libraryReviewsBySubject.values where review.subject.kind == .song {
            let songID = review.subject.entityID
            if let existing = winningByID[songID] {
                winningByID[songID] = LibraryReviewReconciliationPolicy.winner(local: existing, remote: review)
            } else {
                winningByID[songID] = review
            }
        }
        var result: [String: Int] = [:]
        result.reserveCapacity(winningByID.count)
        for (songID, review) in winningByID where !review.isDeleted {
            if let rating = clampedRating(review.rating) {
                result[songID] = rating
            }
        }
        return result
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

    /// 查询单首歌的 1–5 星评分；无服务端目标映射时直接走 O(1) 缓存，否则复用已持有的 `song` 调和，不读整库。
    @MainActor
    static func rating(
        for song: Song,
        in library: MusicLibrary,
        cached: [String: Int]? = nil
    ) -> Int? {
        guard !library.libraryReviewsBySubject.isEmpty else { return nil }
        if let cached, library.serverRatingTargetProvider == nil {
            return clampedRating(cached[song.id])
        }
        if let review = library.storedLibraryReview(for: .song(song.id), song: song), !review.isDeleted {
            return clampedRating(review.rating)
        }
        return cached.flatMap { clampedRating($0[song.id]) }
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

    nonisolated static func sortIDs(
        _ ids: [String],
        ratings: [String: Int],
        order: MacSongRatingSortOrder
    ) -> [String] {
        ids.sorted { lhs, rhs in
            compare(lhsID: lhs, rhsID: rhs, ratings: ratings, order: order)
        }
    }

    @MainActor
    static func sortedRowIdentities(
        _ rows: [SongListRowIdentity],
        in library: MusicLibrary,
        order: MacSongRatingSortOrder?
    ) -> [SongListRowIdentity] {
        guard let order else { return rows }
        let ratings = ratingsByID(in: library)
        return rows.sorted { compare(lhsID: $0.id, rhsID: $1.id, ratings: ratings, order: order) }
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

/// SwiftUI 歌曲表格（专辑、歌单等共享行）评分列视图：仅在评分列开启时实例化并按 `libraryReviewRevision` 更新。
struct MacSongTableRatingCell: View {
    @Environment(MusicLibrary.self) private var library
    let song: Song
    var overrideRating: Int? = nil

    var body: some View {
        let rating = MacSongRatingLookup.clampedRating(overrideRating)
            ?? MacSongRatingLookup.clampedRating(library.libraryReview(for: .song(song.id), song: song)?.rating)
        Text(verbatim: MacSongRatingLookup.starText(for: rating))
            .font(.system(size: rating != nil ? 10.5 : 11.5, design: rating != nil ? .default : .monospaced))
            .foregroundStyle(rating != nil ? Color.orange : PMColor.textFaint)
            .lineLimit(1)
            .accessibilityLabel(rating.map { Text(verbatim: "\($0) / 5") } ?? Text("songs_column_rating"))
    }
}
#endif
