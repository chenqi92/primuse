import Foundation
import PrimuseKit

/// 整张专辑播放跳过标了「不喜欢」的歌,和 iPhone、Mac 同一条规则(`WholeCollectionDislikePolicy`):
/// 点的那一首照放,整张都是不喜欢的照常放。
extension TVStore {
    func albumPlaybackSongIDs(_ albumID: String, keeping chosenID: String? = nil) -> [String] {
        songIDs(forAlbum: albumID).skippingDisliked(library.dislikedSongIDs, keeping: chosenID)
    }
}
