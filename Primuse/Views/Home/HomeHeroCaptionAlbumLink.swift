#if os(iOS)
import PrimuseKit
import SwiftUI

/// 首页顶部轮播的歌名:点了进这首歌的专辑。专辑按 id 在主线程外读(`visibleAlbumOffTheMain`),读到之前歌名照常显示、
/// 只是还不能点。body 里不同步按 id 读专辑:目录的读连接池只有两条,被整库计算占着时主线程排在后面等,
/// 等过看门狗的时限就被系统结束。
struct HomeHeroCaptionAlbumLink<Label: View>: View {
    @Environment(MusicLibrary.self) private var library

    /// nil:不给链接(轮播不能交互,或这首歌没有专辑)。
    let albumID: String?
    @ViewBuilder let label: () -> Label

    @State private var loaded: (key: ReadKey, album: Album?)?

    private struct ReadKey: Equatable {
        let albumID: String
        /// 专辑变了(可见专辑、目录的专辑修订号)就重读。
        let albumsRevision: Int
        let catalogAlbums: UInt64?
    }

    var body: some View {
        Group {
            if let album = currentAlbum {
                NavigationLink(value: album) {
                    label().contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // 和首页其它专辑入口一样,专辑页从这里放大展开、返回时缩回来。
                .mediaZoomSource(.album, id: album.id)
                .accessibilityHint(Text("go_to_album"))
            } else {
                label()
            }
        }
        .task(id: readKey) {
            guard let key = readKey else { return }
            let album = await library.visibleAlbumOffTheMain(key.albumID)
            guard !Task.isCancelled else { return }
            loaded = (key, album)
        }
    }

    private var readKey: ReadKey? {
        guard let albumID else { return nil }
        return ReadKey(albumID: albumID, albumsRevision: library.visibleAlbumsRevision,
                       catalogAlbums: library.catalogHost?.revisions.albums)
    }

    /// 只给这张专辑读到的;换了歌(专辑)而新的还没读到时不给上一张的。
    private var currentAlbum: Album? {
        guard let loaded, loaded.key.albumID == albumID else { return nil }
        return loaded.album
    }
}
#endif
