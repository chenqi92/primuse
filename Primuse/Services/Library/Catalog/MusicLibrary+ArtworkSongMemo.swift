import Foundation
import PrimuseKit

/// 电视专辑、艺人卡片「借哪一首歌的封面」的答案缓存。
/// 卡片的 `body` 会把这个答案读很多遍(歌曲 id、封面引用、各种身份串、`.task(id:)`),每读一次就从目录取整张专辑
/// (或艺人名下全部歌曲)再比一遍;这里按「这个所有者 + 它自己的封面令牌」记住比出来的那一首,同一个令牌下只算一次。
/// 比较仍是 `MusicLibrary.scopedPreferredArtworkSong`,所以挑哪一首、先后规则(`artworkFallbackPrecedes`)都不变。
/// 失效只有两条:所有者自己的 `artworkLookupToken` 变了(同以前卡片重新求值的条件),或歌曲模型换代、换了曲库。
/// 有上限,满了整体放掉重来;只是缓存,不观察,观察由令牌的 `revision` 读取承担。
@MainActor
final class ArtworkSongResolutionMemo {
    static let shared = ArtworkSongResolutionMemo()
    static let capacity = 512

    private struct Entry {
        let revision: Int
        let song: Song?
    }

    private var generation: UInt64?
    private var libraryIdentity: ObjectIdentifier?
    private var entries: [MusicLibrary.ArtworkLookupKey: Entry] = [:]

    #if DEBUG
    /// 真正去目录取整张专辑(整个艺人)再比较的次数,给测试数「一张卡片求值一遍读了几次」。
    private(set) var resolutionCount = 0
    #endif

    init() {}

    var entryCount: Int { entries.count }

    func song(
        for key: MusicLibrary.ArtworkLookupKey,
        revision: Int,
        generation current: UInt64,
        library: MusicLibrary,
        resolve: () -> Song?
    ) -> Song? {
        let identity = ObjectIdentifier(library)
        if generation != current || libraryIdentity != identity {
            generation = current
            libraryIdentity = identity
            entries.removeAll(keepingCapacity: true)
        }
        if let entry = entries[key], entry.revision == revision { return entry.song }
        #if DEBUG
        resolutionCount += 1
        #endif
        let song = resolve()
        if entries.count >= Self.capacity, entries[key] == nil { entries.removeAll(keepingCapacity: true) }
        entries[key] = Entry(revision: revision, song: song)
        return song
    }
}

extension MusicLibrary {
    /// 同 `scopedPreferredArtworkSong(forAlbumID:)`,同一个封面令牌下只取一次。
    func memoizedScopedPreferredArtworkSong(forAlbumID albumID: String) -> Song? {
        memoizedArtworkSong(for: .album(albumID)) { scopedPreferredArtworkSong(forAlbumID: albumID) }
    }

    /// 同 `scopedPreferredArtworkSong(forArtistID:)`,同一个封面令牌下只取一次。
    func memoizedScopedPreferredArtworkSong(forArtistID artistID: String) -> Song? {
        memoizedArtworkSong(for: .artist(artistID)) { scopedPreferredArtworkSong(forArtistID: artistID) }
    }

    private func memoizedArtworkSong(for key: ArtworkLookupKey, resolve: () -> Song?) -> Song? {
        // 读令牌的 revision 既是失效依据,也是这次求值对「这张卡片的封面歌」的观察。
        let revision = artworkLookupToken(for: key).revision
        return ArtworkSongResolutionMemo.shared.song(
            for: key,
            revision: revision,
            generation: songMutationGenerationForMaintenance,
            library: self,
            resolve: resolve
        )
    }
}
