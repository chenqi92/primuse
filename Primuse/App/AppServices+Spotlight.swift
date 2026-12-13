import Foundation
import Observation

extension AppServices {
    /// 启动时只恢复上次中断的 Spotlight 工作；已确认干净的 manifest 不再
    /// 全库核对。之后 library token 翻动只提交新增、修改和删除的条目。
    /// Observation 自动 re-arm,跟 MacMenuBarController 的 observePlayerState
    /// 是同一个模式。
    func observeSpotlightSynchronization() {
        let library = self.musicLibrary
        let index = self.spotlightIndex
        // 等 CloudKit 先拉一拨远端歌单 / 设置，服务自身还会再做一次去抖。
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            // Stage 2: 这条定时器可能早于库发布。空模型会让恢复中的同步把整份
            // Spotlight 索引当成"全部已删除"提交掉, 发布后再全量重建一遍。
            library.onReady { index.synchronizeIfNeeded(library: library) }
        }

        // Stage 2b: token 观察者同样要等发布。同步启动时这次 revision bump
        // 发生在 `MusicLibrary.init` 内部(观察者还没装), 干净的 manifest 因此
        // 能跨启动保持干净; 异步路径下 bump 挪到了发布那一刻, 装在发布之前
        // 就等于每次冷启动都把索引标脏, 再在下一个后台窗口跑一次整库比对。
        library.onReady { [weak self] in
            self?.observeSpotlightLibraryToken(library: library, index: index)
        }

        // 「下载全部封面和歌词」存下了新封面:曲库没变,但搜索结果该换上封面了。
        sourceManager.onCompanionArtworkDownloaded = { [weak library, weak index] in
            guard let library, let index else { return }
            index.artworkAvailabilityChanged(library: library)
        }
    }

    private func observeSpotlightLibraryToken(
        library: MusicLibrary,
        index: SpotlightIndexService
    ) {
        withObservationTracking {
            _ = library.spotlightIndexRevision
            _ = library.playlistCollectionRevision
            // 藏起 / 取消隐藏歌单(#589):藏起来的不进 Spotlight。
            _ = PlaylistHiddenState.shared.revision
        // self 必须写进外层捕获列表:内层 Task 单独写 [weak self] 只管住了 Task,
        // 外层这个 onChange 闭包仍然隐式强引用 self,等于观察链把 AppServices 钉住。
        } onChange: { [weak self, weak library, weak index] in
            SpotlightIndexService.persistLibraryChangePending()
            Task { @MainActor in
                guard let self, let library, let index else { return }
                // 曲库改动(扫描提交与随后的同步、重算)成串地来,每一轮要拿着全部专辑与艺人(真机约 120 MB):等安静一分钟再收录。
                index.scheduleSynchronization(library: library, settle: .seconds(60))
                #if os(iOS)
                self.refreshSiriCatalog()
                #endif
                self.scheduleSourceSongCountReconciliation()
                self.observeSpotlightLibraryToken(library: library, index: index)
            }
        }
    }
}
