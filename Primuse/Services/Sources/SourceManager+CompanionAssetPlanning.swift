import Foundation
import PrimuseKit

extension SourceManager {
    /// 「下载全部封面和歌词」的计划,一批一批的歌喂进来(`add`),最后再收艺人与歌单的封面(`finish`)。
    /// 整库的歌不必同时在内存里:每批只留下缺封面、缺歌词的那几首,其余看完就丢。
    struct CompanionAssetPlanBuilder: Sendable {
        private var groupIndex: [String: Int] = [:]
        private var coverGroups: [[Song]] = []
        // crash-pattern: allow library-array-property transient explicit user-triggered missing-lyrics download plan released when download ends
        private var lyricsSongs: [Song] = []
        private var collectionArtwork: [CompanionCollectionArtwork] = []
        private var seenArtwork = Set<CompanionCollectionArtwork>()

        nonisolated init() {}

        nonisolated mutating func add(_ songs: [Song], store: MetadataAssetStore) throws {
            try Task.checkCancellation()
            for song in songs {
                try Task.checkCancellation()
                guard song.sourceID != AppleMusicLibraryIdentity.sourceID else { continue }
                if let reference = song.coverArtFileName, !reference.isEmpty,
                   !CachedArtworkView.shouldIgnoreGenericFolderCover(ref: reference, filePath: song.filePath),
                   !SourceManager.hasStoredCover(song, reference: reference, store: store) {
                    let key = song.sourceID + "\u{1F}" + reference
                    if let index = groupIndex[key] {
                        coverGroups[index].append(song)
                    } else {
                        groupIndex[key] = coverGroups.count
                        coverGroups.append([song])
                    }
                }
                if !PodcastPlaybackSong.isEpisode(song),
                   !store.hasCachedLyricsFile(forSongID: song.id),
                   !store.hasConfirmedSourceLyricsAbsence(for: song),
                   !(song.lyricsFileName.map { store.hasLyricsFile(named: $0) } ?? false) {
                    lyricsSongs.append(song)
                }
            }
        }

        /// 艺人一批一批喂进来(`thumbnailPath` 已是各自的封面引用);只留本机还没有图的那几位的条目。
        nonisolated mutating func addArtists(_ artists: [Artist], store: MetadataAssetStore) throws {
            for artist in artists {
                try Task.checkCancellation()
                guard let reference = artist.thumbnailPath,
                      let owned = SourceOwnedArtworkReference.resolve(reference),
                      owned.sourceID != AppleMusicLibraryIdentity.sourceID else { continue }
                let baseID = SubsonicArtistArtworkRequest.cacheID(artistID: artist.id, reference: reference)
                let fullID = ArtistArtworkResolutionPolicy.cacheID(baseID: baseID, maximumPixels: 1536)
                guard !store.hasReadableArtistImage(forArtistID: baseID),
                      !store.hasReadableArtistImage(forArtistID: fullID) else { continue }
                let item = CompanionCollectionArtwork(sourceID: owned.sourceID, reference: owned.reference, artistCacheID: baseID)
                if seenArtwork.insert(item).inserted { collectionArtwork.append(item) }
            }
        }

        nonisolated func finish(playlists: [Playlist], store: MetadataAssetStore) throws -> CompanionAssetPlan {
            var collectionArtwork = collectionArtwork
            var seen = seenArtwork
            for playlist in playlists {
                try Task.checkCancellation()
                guard !playlist.isDeleted, playlist.hasDedicatedCoverArt, let reference = playlist.coverArtPath,
                      let sourceID = MirrorPlaylistSuppressionPolicy.key(forPlaylistID: playlist.id)?.sourceID,
                      sourceID != AppleMusicLibraryIdentity.sourceID,
                      !store.hasFreshSourceCover(sourceID: sourceID, reference: reference, maximumPixels: 480, checksAge: false),
                      groupIndex[sourceID + "\u{1F}" + reference] == nil else { continue }
                let item = CompanionCollectionArtwork(sourceID: sourceID, reference: reference)
                if seen.insert(item).inserted { collectionArtwork.append(item) }
            }
            let usage = try store.artworkContentUsage()
            return CompanionAssetPlan(
                coverGroups: coverGroups,
                lyricsSongs: lyricsSongs,
                collectionArtwork: collectionArtwork,
                existingCoverCount: usage.count,
                existingCoverBytes: usage.bytes
            )
        }
    }
}
