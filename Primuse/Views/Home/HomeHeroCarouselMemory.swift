#if os(iOS)
import PrimuseKit

/// 首页顶部封面轮播上一次的样子：哪一组歌、居中的是第几张、亮出来没有。只在这次运行里记着。
///
/// 首页顶部切到电台、有声书再切回来（或在全部与音乐之间切换）时整面重建，轮播也跟着重建；
/// 同一组歌时照这里停在原来那张、直接亮出来，不再先盖骨架、从中间那张重新开始（#283 同类问题）。换了一组就不用。
@MainActor
enum HomeHeroCarouselMemory {
    private static var songIDs: [String] = [] // crash-pattern: allow song-id-collection-property bounded up to 15 Home hero carousel song IDs
    private static var centeredIndex: Int?
    private static var isRevealed = false

    static func centeredIndex(for songs: [Song]) -> Int? {
        guard matches(songs), let centeredIndex, songs.indices.contains(centeredIndex) else { return nil }
        return centeredIndex
    }

    static func wasRevealed(_ songs: [Song]) -> Bool {
        matches(songs) && isRevealed
    }

    static func note(_ songs: [Song], centeredIndex: Int, revealed: Bool) {
        guard !songs.isEmpty else { return }
        if !matches(songs) {
            songIDs = songs.map(\.id)
            isRevealed = false
        }
        self.centeredIndex = centeredIndex
        isRevealed = isRevealed || revealed
    }

    static func reset() {
        songIDs = []
        centeredIndex = nil
        isRevealed = false
    }

    private static func matches(_ songs: [Song]) -> Bool {
        !songs.isEmpty && songs.count == songIDs.count && zip(songs, songIDs).allSatisfy { $0.id == $1 }
    }
}
#endif
