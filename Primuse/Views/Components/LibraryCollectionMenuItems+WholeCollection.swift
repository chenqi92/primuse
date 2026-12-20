import SwiftUI
import PrimuseKit

/// 专辑、艺人菜单里的播放与排队。`songs()` 一次只读前 `LibraryScale.maxMaterializedRows` 首;读满一批说明集合可能更大,
/// 这时改按 `wholeCollectionIDs` 给的全部歌曲 id 播放与排队,不默默只管前 5,000 首。
extension LibraryCollectionMenuItems {
    /// `songs()` 读满了一批时,整个集合的 id(读不出来或没读满为 nil,照旧按这一批)。
    private func idsBeyondTheBatch(_ batch: [Song]) -> [String]? {
        guard batch.count >= LibraryScale.maxMaterializedRows else { return nil }
        guard let wholeCollectionIDs else { return nil }
        if let ids = wholeCollectionIDs() { return ids }
        MusicLibrary.reportWholeCollectionReadFailure("collection songs")
        return nil
    }

    func queueNext() {
        let batch = songs()
        guard let ids = idsBeyondTheBatch(batch) else {
            _ = player.insertNextInQueue(batch.filteredPlayable())
            return
        }
        Task { _ = await player.insertNextInQueue(queueIDs: ids) }
    }

    func queueEnd() {
        let batch = songs()
        guard let ids = idsBeyondTheBatch(batch) else {
            player.appendToQueue(batch.filteredPlayable())
            return
        }
        Task { await player.appendToQueue(queueIDs: ids) }
    }

    /// 整张专辑、整个歌单、一位艺人(`recentItem` 是艺人的菜单)播放跳过「不喜欢」的歌(`WholeCollectionDislikePolicy`);
    /// 别的集合与「不喜欢的歌」歌单照旧。
    static func skipsDislikes(donation: SiriMediaDonationContainer?, recentItem: RecentPlaybackItem?) -> Bool {
        switch donation {
        case .album: true
        case .playlist(let id): id != MusicLibrary.dislikedSongsPlaylistID
        case nil: recentItem?.kind == .artist
        }
    }

    private var skippedDislikes: Set<String> {
        Self.skipsDislikes(donation: donation, recentItem: recentItem) ? player.library?.dislikedSongIDs ?? [] : []
    }

    func play(shuffled: Bool) {
        let batch = songs()
        let wholeIDs = idsBeyondTheBatch(batch)?.skippingDisliked(skippedDislikes)
        let playable = wholeIDs == nil ? batch.filteredPlayable().skippingDisliked(skippedDislikes) : []
        guard wholeIDs != nil || !playable.isEmpty else { return }
        if let donation { SiriMediaInteractionDonor.donate(donation, shuffled: shuffled) }
        let item: RecentPlaybackItem?
        if let recentItem { item = recentItem }
        else {
            switch donation {
            case .album(let id): item = .init(kind: .album, entityID: id)
            case .playlist(let id): item = .init(kind: .playlist, entityID: id)
            case nil: item = nil
            }
        }
        if let wholeIDs {
            player.playQueueIDs(wholeIDs, shuffled: shuffled, recentItem: item)
            return
        }
        let queue = shuffled ? player.shufflePlayOrder(playable) : playable
        if shuffled { player.shuffleEnabled = true }
        Task { await player.play(queue: queue, startingAt: 0, recentItem: item) }
    }
}
