#if os(tvOS)
import Foundation
import PrimuseKit

@MainActor
private enum TVRatingPlaylistCoordinator {
    private struct Request: Equatable {
        let reviewRevision: Int
        let contentRevision: Int
    }

    private struct Slot {
        var request: Request?
        var task: Task<Void, Never>?
    }

    private static var slots: [ObjectIdentifier: Slot] = [:]

    static func schedule(
        for store: TVStore,
        reviewRevision: Int,
        contentRevision: Int,
        operation: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        let key = ObjectIdentifier(store)
        let request = Request(reviewRevision: reviewRevision, contentRevision: contentRevision)
        if let existing = slots[key], existing.request == request, let task = existing.task {
            return task
        }
        slots[key]?.task?.cancel()
        let task = Task { @MainActor in
            await operation()
            if slots[key]?.request == request {
                slots[key]?.task = nil
            }
        }
        slots[key] = Slot(request: request, task: task)
        return task
    }

    static func cancel(for store: TVStore) {
        let key = ObjectIdentifier(store)
        slots[key]?.task?.cancel()
        slots.removeValue(forKey: key)
    }
}

extension TVStore {
    private struct RatedCandidate: Sendable {
        let id: String
        let rating: Int
        let version: TimeInterval
    }

    private struct BuiltRatingPlaylists: Sendable {
        let playlists: [TVPlaylist]
        // crash-pattern: allow song-id-collection-property 仅保存用户手写评分(3–5 星)曲目的 3 组自动星级歌单 ID
        let songIDsByPlaylist: [String: [String]]
    }

    func resetRatingPlaylistCache() {
        TVRatingPlaylistCoordinator.cancel(for: self)
        cachedRatingPlaylists = []
        ratingPlaylistSongIDs = [:]
        ratingPlaylistReviewRevision = -1
        ratingPlaylistContentRevision = -1
    }

    func scheduleRatingPlaylistRebuildIfNeeded() {
        _ = startRatingPlaylistRebuildIfNeeded()
    }

    /// Awaits an up-to-date off-main build of the automatic 5★ / 4★+ / 3★+ rating playlists.
    func prepareRatingPlaylists() async {
        for _ in 0..<4 {
            guard let task = startRatingPlaylistRebuildIfNeeded() else { return }
            await task.value
            if ratingPlaylistReviewRevision == library.libraryReviewRevision,
               ratingPlaylistContentRevision == libraryContentRevision {
                return
            }
        }
    }

    @discardableResult
    private func startRatingPlaylistRebuildIfNeeded() -> Task<Void, Never>? {
        let reviewRevision = library.libraryReviewRevision
        let contentRevision = libraryContentRevision
        guard ratingPlaylistReviewRevision != reviewRevision
                || ratingPlaylistContentRevision != contentRevision else {
            return nil
        }
        let lowest = Self.ratingPlaylistRatings.min() ?? 1
        var candidates: [RatedCandidate] = []
        for review in library.allLibraryReviews where review.subject.kind == .song && !review.isDeleted {
            guard let rating = LibraryReviewPreferences.normalizedRating(review.rating),
                  rating >= lowest else { continue }
            candidates.append(RatedCandidate(id: review.subject.entityID, rating: rating, version: review.ratingVersion))
        }
        if candidates.isEmpty {
            TVRatingPlaylistCoordinator.cancel(for: self)
            ratingPlaylistSongIDs = [:]
            cachedRatingPlaylists = []
            ratingPlaylistReviewRevision = reviewRevision
            ratingPlaylistContentRevision = contentRevision
            return nil
        }
        candidates.sort { $0.rating != $1.rating ? $0.rating > $1.rating : $0.version > $1.version }

        let fiveStarFormat = String(localized: "library_review_star_format")
        let atLeastFormat = String(localized: "library_review_star_at_least_format")
        let thresholds = Self.ratingPlaylistRatings

        guard let host = library.catalogHost, host.revisions.isReadable else {
            // Fallback only when no catalog reader is active (e.g. cold boot before catalog opens).
            let visible = candidates.filter { library.visibleSong(id: $0.id) != nil }
            var byPlaylist: [String: [String]] = [:]
            let playlists = thresholds.compactMap { threshold -> TVPlaylist? in
                let ids = visible.filter { $0.rating >= threshold }.map(\.id)
                guard !ids.isEmpty else { return nil }
                let id = "rating:\(threshold)"
                byPlaylist[id] = ids
                let covers = ids.prefix(4).compactMap { library.song(id: $0) }
                let format = threshold >= 5 ? fiveStarFormat : atLeastFormat
                return TVPlaylist(
                    id: id,
                    name: String(format: format, threshold),
                    kind: .rated,
                    count: ids.count,
                    artworkSignature: "\(id):" + covers.map(\.id).joined(separator: ","),
                    artworkCandidates: covers.map {
                        TVPlaylistArtworkCandidate(
                            id: $0.id, kind: .song, songID: $0.id,
                            coverRef: $0.coverArtFileName, sourceID: $0.sourceID
                        )
                    }
                )
            }
            ratingPlaylistSongIDs = byPlaylist
            cachedRatingPlaylists = playlists
            ratingPlaylistReviewRevision = reviewRevision
            ratingPlaylistContentRevision = contentRevision
            return nil
        }

        let reader = host.reader
        let pendingSnapshot = host.pendingWrites.pendingLookups()
        let disabledSourceIDs = library.disabledSourceIDs
        let capturedCandidates = candidates
        return TVRatingPlaylistCoordinator.schedule(
            for: self,
            reviewRevision: reviewRevision,
            contentRevision: contentRevision
        ) { [weak self] in
            let built: BuiltRatingPlaylists? = try? await reader.readCancellable(qos: .userInitiated) { catalog, cancellation in
                try cancellation.check()
                let allIDs = Array(Set(capturedCandidates.map(\.id)))
                var visibleIDs = Set<String>()
                var coverCandidates: [String: Song] = [:]
                var queryIDs: [String] = []
                visibleIDs.reserveCapacity(allIDs.count)
                for id in allIDs {
                    switch pendingSnapshot[id] ?? .unknown {
                    case .deleted:
                        continue
                    case .present(let song):
                        if !disabledSourceIDs.contains(song.sourceID) {
                            visibleIDs.insert(song.id)
                            coverCandidates[song.id] = song
                        }
                    case .unknown, .renamed:
                        queryIDs.append(id)
                    }
                }
                for start in stride(from: 0, to: queryIDs.count, by: 512) {
                    try cancellation.check()
                    let slice = Array(queryIDs[start..<min(queryIDs.count, start + 512)])
                    for song in try catalog.songs(ids: slice, scope: .visible) {
                        visibleIDs.insert(song.id)
                    }
                }
                let visible = capturedCandidates.filter { visibleIDs.contains($0.id) }
                var neededCoverIDs = Set<String>()
                var idsByThreshold: [(threshold: Int, ids: [String])] = []
                for threshold in thresholds {
                    let ids = visible.filter { $0.rating >= threshold }.map(\.id)
                    guard !ids.isEmpty else { continue }
                    idsByThreshold.append((threshold, ids))
                    for coverID in ids.prefix(4) where coverCandidates[coverID] == nil {
                        neededCoverIDs.insert(coverID)
                    }
                }
                if !neededCoverIDs.isEmpty {
                    for song in try catalog.songs(ids: Array(neededCoverIDs), scope: .visible) {
                        coverCandidates[song.id] = song
                    }
                }
                var byPlaylist: [String: [String]] = [:]
                let playlists: [TVPlaylist] = idsByThreshold.map { threshold, ids in
                    let id = "rating:\(threshold)"
                    byPlaylist[id] = ids
                    let covers = ids.prefix(4).compactMap { coverCandidates[$0] }
                    let format = threshold >= 5 ? fiveStarFormat : atLeastFormat
                    return TVPlaylist(
                        id: id,
                        name: String(format: format, threshold),
                        kind: .rated,
                        count: ids.count,
                        artworkSignature: "\(id):" + covers.map(\.id).joined(separator: ","),
                        artworkCandidates: covers.map {
                            TVPlaylistArtworkCandidate(
                                id: $0.id, kind: .song, songID: $0.id,
                                coverRef: $0.coverArtFileName, sourceID: $0.sourceID
                            )
                        }
                    )
                }
                return BuiltRatingPlaylists(playlists: playlists, songIDsByPlaylist: byPlaylist)
            }
            guard let self, !Task.isCancelled else { return }
            guard self.library.libraryReviewRevision == reviewRevision,
                  self.libraryContentRevision == contentRevision else {
                self.scheduleRatingPlaylistRebuildIfNeeded()
                return
            }
            guard let built else { return }
            self.ratingPlaylistSongIDs = built.songIDsByPlaylist
            self.cachedRatingPlaylists = built.playlists
            self.ratingPlaylistReviewRevision = reviewRevision
            self.ratingPlaylistContentRevision = contentRevision
            self.ratingPlaylistsRevision &+= 1
        }
    }

    /// Resolves the "Recently Added" playback queue off `@MainActor` without synchronous SQLite scans.
    func recentlyAddedPlaybackIDsOffTheMain(includingExternalSongs: Bool) async -> [String] {
        let nonMusic = library.nonMusicSongIDs
        let disliked = library.dislikedSongIDs
        let cachedHomeIDs = recentlyAddedAlbumsForHome(includingExternalSongs: includingExternalSongs).map(\.id)
        if let reader = readableCatalogReader {
            let resolved: [String]? = try? await reader.readCancellable(qos: .userInitiated) { catalog, cancellation in
                try cancellation.check()
                let albumIDs: [String]
                if !cachedHomeIDs.isEmpty {
                    albumIDs = cachedHomeIDs
                } else {
                    let keys = Array(
                        try catalog.recentlyAddedAlbumBrowseKeys(includingExternalSongs: includingExternalSongs)
                            .keys.prefix(12)
                    )
                    albumIDs = try catalog.albums(keys: keys, visibleCounts: true).map(\.id)
                }
                var grouped: [[Song]] = []
                grouped.reserveCapacity(albumIDs.count)
                for albumID in albumIDs {
                    try cancellation.check()
                    let rowids = try catalog.albumSongRowList(albumID: albumID).rowids
                    let slice = Array(rowids.prefix(LibraryScale.maxMaterializedRows))
                    let tracks = try catalog.songs(rowids: slice).filter { song in
                        song.isPlayable
                            && !nonMusic.contains(song.id)
                            && !disliked.contains(song.id)
                            && (includingExternalSongs || song.isExternal != true)
                    }
                    grouped.append(tracks)
                }
                return RecentlyAddedAlbumPolicy.playbackQueue(albumSongs: grouped).map(\.id)
            }
            if let resolved { return resolved }
        }
        let albumIDs = !cachedHomeIDs.isEmpty
            ? cachedHomeIDs
            : recentlyAddedAlbums(includingExternalSongs: includingExternalSongs).map(\.id)
        return library.recentlyAddedPlaybackQueue(
            albumIDs: albumIDs,
            includingExternalSongs: includingExternalSongs
        ).map(\.id)
    }
}
#endif
