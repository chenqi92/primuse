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

    /// 全部播放、随机播放跳过「不喜欢」的歌(`ArtistPlaybackQueue`)。
    func playAll(shuffled: Bool) {
        guard NavigationTransitionPlaybackGate.allowsPlayback(for: .artist, id: artist.id) else { return }
        let disliked = library.dislikedSongIDs
        if let ids = wholeArtistSongIDs {
            guard let start = ArtistPlaybackQueue.ids(ids, disliked: disliked) else { return }
            player.playQueueIDs(start.queue, shuffled: shuffled, recentItem: .init(kind: .artist, entityID: artist.id))
            return
        }
        guard let start = ArtistPlaybackQueue.songs(songs, disliked: disliked) else { return }
        let queue = shuffled ? player.shufflePlayOrder(start.queue) : start.queue
        if shuffled { player.shuffleEnabled = true }
        Task { await player.play(queue: queue, startingAt: 0, recentItem: .init(kind: .artist, entityID: artist.id)) }
    }

    /// 点常听歌曲里的一首:从它放起,后面接这位艺人别的歌,跳过其中「不喜欢」的;点的这一首照放。
    func playSong(_ song: Song) {
        guard NavigationTransitionPlaybackGate.allowsPlayback(for: .artist, id: artist.id) else { return }
        let disliked = library.dislikedSongIDs
        if let ids = wholeArtistSongIDs, let start = ArtistPlaybackQueue.ids(ids, disliked: disliked, startingAt: song.id) {
            SiriMediaInteractionDonor.donate(song: song)
            Task {
                await player.play(
                    queueIDs: start.queue, startingAt: start.index, order: .rotatedToStart, playableOnly: false, startsAtChosenSong: true,
                    recentItem: .init(kind: .artist, entityID: artist.id)
                )
            }
            return
        }
        guard let start = ArtistPlaybackQueue.songs(songs, disliked: disliked, startingAt: song.id) else { return }
        SiriMediaInteractionDonor.donate(song: song)
        Task { await player.play(queue: start.queue, startingAt: start.index, startsAtChosenSong: true, recentItem: .init(kind: .artist, entityID: artist.id)) }
    }
}

/// 从一位艺人起播(艺人页的全部播放、随机、常听歌曲,「全部歌曲」里点一首)排进队列的歌:和整张专辑、整个歌单一样
/// 跳过「不喜欢」的(`WholeCollectionDislikePolicy`)。点的那一首照放,起点按跳过之后的位置算;歌全是不喜欢的照常放。
/// 只在这位艺人的歌(列表读到的一批,或读满一批时的全部 id)上筛,不碰整库。
enum ArtistPlaybackQueue {
    /// 歌曲数组:先筛能放的,再跳过不喜欢的。`chosenID` 是点的那一首,它不在能放的歌里时 nil;没点哪一首时一首都没有为 nil。
    static func songs(_ songs: [Song], disliked: Set<String>, startingAt chosenID: String? = nil) -> (queue: [Song], index: Int)? {
        let queue = songs.filteredPlayable().skippingDisliked(disliked, keeping: chosenID)
        guard let chosenID else { return queue.isEmpty ? nil : (queue: queue, index: 0) }
        guard let index = queue.firstIndex(where: { $0.id == chosenID }) else { return nil }
        return (queue: queue, index: index)
    }

    /// 全部歌曲的 id(能不能放交给队列在后台筛)。点的那一首不在里面时 nil;没点哪一首时一首都没有为 nil。
    static func ids(_ ids: [String], disliked: Set<String>, startingAt chosenID: String? = nil) -> (queue: [String], index: Int)? {
        let queue = ids.skippingDisliked(disliked, keeping: chosenID)
        guard let chosenID else { return queue.isEmpty ? nil : (queue: queue, index: 0) }
        guard let index = queue.firstIndex(of: chosenID) else { return nil }
        return (queue: queue, index: index)
    }
}
