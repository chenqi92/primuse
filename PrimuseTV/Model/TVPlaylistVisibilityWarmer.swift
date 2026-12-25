#if os(tvOS)
import Foundation
import Observation

/// 歌单页先要藏掉「整张都在停用的源、不放进资料库的文件夹里」的歌单,判断时得按歌单里的每首歌去目录查。视图在主线程上问
/// `MusicLibrary.playlists`(有缓存),缓存没暖好就在主线程上现查:有停用源的库每次曲库有变动后再进歌单页,
/// 切页那一帧要卡半秒多。这里在后台先算好:曲库内容、歌单或停用的源一变,等一会儿调一次
/// `playlistsOffTheMain()` 把那份缓存填上。没有停用的源、也没有这种文件夹时什么都不做。
@MainActor
final class TVPlaylistVisibilityWarmer {
    static let shared = TVPlaylistVisibilityWarmer()

    /// 扫描时曲库一阵一阵地变:停稳这么久才算一次,也让开刚启动最忙的那几秒。
    private static let settleDelay: Duration = .seconds(2)

    private weak var store: TVStore?
    private var task: Task<Void, Never>?

    func start(store: TVStore) {
        guard self.store == nil else { return }
        self.store = store
        observe()
        schedule()
    }

    private func observe() {
        guard let store else { return }
        withObservationTracking {
            _ = store.libraryContentRevision
            _ = store.library.playlistCollectionRevision
            _ = store.library.disabledSourceIDs
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.schedule()
                self?.observe()
            }
        }
    }

    private func schedule() {
        task?.cancel()
        task = Task { [weak self] in
            try? await Task.sleep(for: Self.settleDelay)
            guard !Task.isCancelled, let library = self?.store?.library, library.hidesSomePlaylists else { return }
            _ = await library.playlistsOffTheMain()
        }
    }
}
#endif
