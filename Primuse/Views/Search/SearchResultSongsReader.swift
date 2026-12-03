import PrimuseKit
import SwiftUI

/// 搜索结果的「播放」「⋯」要的那一组歌。调用方已经取好的(歌单、目录那一行)直接用;专辑、艺人的在主线程外读
/// (`MusicLibrary.albumSongsOffTheMain` / `artistSongsOffTheMain`),目录变了再读,读到之前按钮先不能点。
///
/// 以前每张卡片在 body 里同步读一遍:一屏八张专辑卡加几行艺人,目录的读连接被整库计算占着时主线程排在后面,
/// 等过看门狗的时限就被杀(PM-NTWKF2,80 万首的设备在曲库升级中)。
struct SearchResultSongsReader<Content: View>: View {
    @Environment(MusicLibrary.self) private var library

    let target: SearchResultActionTarget
    let resolved: [Song]? // crash-pattern: allow library-array-property songs of one search result the caller already read (bounded by its own read)
    @ViewBuilder let content: ([Song]) -> Content

    @State private var loaded: (key: Key, songs: [Song])?

    struct Key: Equatable {
        let target: String
        let version: MusicLibrary.VisibleSongsVersion
        let catalog: [UInt64]?
    }

    var body: some View {
        content(resolved ?? currentSongs)
            .task(id: key) {
                guard let key, let songs = await library.untilTheCatalogAnswers({ await read() }) else { return }
                loaded = (key, songs)
            }
    }

    /// 键变了(目录变了)而新的还没读到时,先用上一份,不把按钮闪成不能点。
    private var currentSongs: [Song] {
        guard let loaded, loaded.key.target == key?.target else { return [] }
        return loaded.songs
    }

    /// 调用方给了歌时 nil(不读)。
    private var key: Key? {
        guard resolved == nil else { return nil }
        let id: String
        switch target {
        case .album(let albumID): id = "album:" + albumID
        case .artist(let artistID): id = "artist:" + artistID
        case .collection(let result): id = "collection:\(result.id)"
        }
        let revisions = library.catalogHost?.revisions
        return Key(target: id, version: library.visibleSongsVersion,
                   catalog: revisions.map { [$0.songs, $0.membership, $0.everything] })
    }

    private func read() async -> [Song]? {
        switch target {
        case .album(let albumID): await library.albumSongsOffTheMain(albumID)
        case .artist(let artistID): await library.artistSongsOffTheMain(artistID)
        case .collection(let result): result.songs(in: library)
        }
    }
}
