#if os(tvOS)
import PrimuseKit
import SwiftUI

extension TVImmersivePlayerView {
    /// 首帧轻量背景占位：在 `watercolorTheater` 复杂纸纹与角色图层挂载前先撑起画面，避免切入时主线程长阻塞。
    var watercolorStagePlaceholder: some View {
        let primary = artworkPalette.primary
        let secondary = artworkPalette.secondary
        return ZStack {
            Color.black
            RadialGradient(
                colors: [primary.opacity(0.32), secondary.opacity(0.16), .clear],
                center: .center,
                startRadius: 80,
                endRadius: 960
            )
        }
        .ignoresSafeArea()
    }

    @MainActor
    func prepareHeavyStageIfNeeded() async {
        guard presentationEffect == .watercolorTheater else {
            if !isHeavyStageMounted { isHeavyStageMounted = true }
            return
        }
        guard !isHeavyStageMounted else { return }
        await Task.yield()
        guard !Task.isCancelled, presentationEffect == .watercolorTheater else { return }
        if reduceMotion {
            isHeavyStageMounted = true
        } else {
            withAnimation(.easeOut(duration: 0.24)) {
                isHeavyStageMounted = true
            }
        }
    }

    /// 没读出来就隔一会儿再读,这期间留着上一份:当成「没有封面」的话画廊一直空着,到下次换歌才有。
    @MainActor
    func scheduleGallerySongsLoad() {
        let excludingSongID = store.nowPlaying.songID
        galleryLoadTask?.cancel()
        galleryLoadTask = Task { @MainActor in
            let fetched = await CatalogRetry.untilAnswered {
                await store.gallerySongsOffTheMain(excludingSongID: excludingSongID, limit: 14)
            }
            guard let fetched, !Task.isCancelled, store.nowPlaying.songID == excludingSongID else { return }
            gallerySongs = fetched
        }
    }
}

/// 封面流两侧跟着播放队列走：接下来的那串一变（换歌、加歌、开关随机）就刷新一次。
struct TVImmersiveQueueObserver: View {
    @Environment(TVStore.self) private var store
    let onChange: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: store.queueUpNextIDs) { _, _ in onChange() }
    }
}

/// 监听轻量目录浏览版本号，避免在视图 `body` 里读取 `store.songs.count` 触发主线程全库解码。
struct TVImmersiveLibraryCountObserver: View {
    @Environment(TVStore.self) private var store
    let onCountChange: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: store.libraryBrowseRevision) { _, _ in onCountChange() }
    }
}
#endif
