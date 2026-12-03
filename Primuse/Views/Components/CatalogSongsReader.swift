import PrimuseKit
import SwiftUI

/// `CatalogSongsReader`、`CatalogGroupSongs` 读哪一组歌。
enum CatalogSongGroup: Hashable {
    case album(String)
    case artist(String)
}

extension CatalogSongGroup {
    /// 读的键:目录变了(键变了)重读。
    struct ReadKey: Equatable {
        let group: CatalogSongGroup
        let version: MusicLibrary.VisibleSongsVersion
        /// 曲库目录的修订号(歌、成员、整份)。没开目录时 nil。
        let catalog: [UInt64]?
    }

    /// 这一刻的键:在 body 里取,目录与可见歌曲的变化都会让页面重新取键。
    @MainActor
    func readKey(library: MusicLibrary) -> ReadKey {
        let revisions = library.catalogHost?.revisions
        return ReadKey(group: self, version: library.visibleSongsVersion,
                       catalog: revisions.map { [$0.songs, $0.membership, $0.everything] })
    }

    /// 在主线程外读(`MusicLibrary.albumSongsOffTheMain` / `artistSongsOffTheMain`);nil:目录此刻答不了。
    @MainActor
    func read(library: MusicLibrary) async -> [Song]? {
        switch self {
        case .album(let id): await library.albumSongsOffTheMain(id)
        case .artist(let id): await library.artistSongsOffTheMain(id)
        }
    }
}

/// 一张专辑、一位艺人的歌,在主线程外读,目录变了再读;读到之前给空,换了键(目录变了)而新的还没读到时先用上一份,不闪空。
///
/// 视图 body 里不同步读专辑、艺人的歌:目录的读连接池只有两条,被整库计算占着时主线程排在后面等,
/// 等过看门狗的时限就被杀(PM-D1J4W9、PM-NTWKF2)。整页到处要用这组歌的(详情页)用 `CatalogGroupSongs`。
struct CatalogSongsReader<Content: View>: View {
    @Environment(MusicLibrary.self) private var library

    /// nil:没有要读的,给空。
    let group: CatalogSongGroup?
    @ViewBuilder let content: ([Song]) -> Content

    @State private var loaded: (key: CatalogSongGroup.ReadKey, songs: [Song])?

    var body: some View {
        content(currentSongs)
            .task(id: group?.readKey(library: library)) {
                guard let key = group?.readKey(library: library),
                      let songs = await library.untilTheCatalogAnswers({ await key.group.read(library: library) }) else { return }
                loaded = (key, songs)
            }
    }

    /// 只给这一组读到的;别的组的那一份(换了专辑、新的还没读到)不给。
    private var currentSongs: [Song] {
        guard let loaded, loaded.key.group == group else { return [] }
        return loaded.songs
    }
}

/// 详情页(专辑、艺人)这一组的歌:同 `CatalogSongsReader`,但放在页面的状态里,整页(计数、时长、分碟、排行、
/// 各个按钮)都从这里取。以前页面的歌是同步读的,一次重绘要读几十遍;80 万首的设备在曲库升级中进专辑页被杀(PM-D1J4W9)。
@MainActor
@Observable
final class CatalogGroupSongs {
    /// 读到的那一份是按哪个键读的;nil:还没读到。
    private(set) var loadedKey: CatalogSongGroup.ReadKey?
    private(set) var songs: [Song] = [] // crash-pattern: allow library-array-property bounded songs of the single displayed album or artist
}

extension CatalogGroupSongs {
    func isLoaded(_ group: CatalogSongGroup) -> Bool { loadedKey?.group == group }

    /// 这一组读到的歌;别的组的那一份(页面换了专辑、新的还没读到)不给。
    func songs(for group: CatalogSongGroup) -> [Song] { isLoaded(group) ? songs : [] }

    func load(_ group: CatalogSongGroup, library: MusicLibrary) async {
        let key = group.readKey(library: library)
        guard let loaded = await library.untilTheCatalogAnswers({ await group.read(library: library) }),
              !Task.isCancelled else { return }
        if !isLoaded(group) || songs != loaded { songs = loaded }
        if loadedKey != key { loadedKey = key }
    }
}
