import SwiftUI
import PrimuseKit

/// 艺人页对这位艺人全部歌曲做的事。列表一次只读前 `LibraryScale.maxMaterializedRows` 首;
/// 歌多到读满一批时,播放与排队改按全部歌曲的 id,不默默只管前 5,000 首。
extension ArtistDetailView {
    /// 列表读满了一批时,这位艺人全部歌曲的 id;没读满(歌没那么多)或读不出来时为 nil,照旧按列表。
    var wholeArtistSongIDs: [String]? {
        guard songs.count >= LibraryScale.maxMaterializedRows else { return nil }
        if let ids = library.artistSongIDs(artist.id) { return ids }
        MusicLibrary.reportWholeCollectionReadFailure("artist songs \(artist.id)")
        return nil
    }

    func insertSongsNext() {
        guard let ids = wholeArtistSongIDs else {
            _ = player.insertNextInQueue(songs.filteredPlayable())
            return
        }
        Task { _ = await player.insertNextInQueue(queueIDs: ids) }
    }

    func appendSongsToQueue() {
        guard let ids = wholeArtistSongIDs else {
            player.appendToQueue(songs.filteredPlayable())
            return
        }
        Task { await player.appendToQueue(queueIDs: ids) }
    }

    func playAll(shuffled: Bool) {
        if let ids = wholeArtistSongIDs {
            player.playQueueIDs(ids, shuffled: shuffled, recentItem: .init(kind: .artist, entityID: artist.id))
            return
        }
        let queue = shuffled ? player.shufflePlayOrder(playableSongs) : playableSongs
        guard !queue.isEmpty else { return }
        if shuffled { player.shuffleEnabled = true }
        Task { await player.play(queue: queue, startingAt: 0, recentItem: .init(kind: .artist, entityID: artist.id)) }
    }

    func playSong(_ song: Song) {
        if let ids = wholeArtistSongIDs, let index = ids.firstIndex(of: song.id) {
            SiriMediaInteractionDonor.donate(song: song)
            Task {
                await player.play(
                    queueIDs: ids, startingAt: index, order: .rotatedToStart, playableOnly: false,
                    recentItem: .init(kind: .artist, entityID: artist.id)
                )
            }
            return
        }
        let queue = playableSongs
        guard let index = queue.firstIndex(where: { $0.id == song.id }) else { return }
        SiriMediaInteractionDonor.donate(song: song)
        Task { await player.play(queue: queue, startingAt: index, startsAtChosenSong: true, recentItem: .init(kind: .artist, entityID: artist.id)) }
    }
}
