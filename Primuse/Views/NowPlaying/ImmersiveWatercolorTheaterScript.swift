import PrimuseKit
import SwiftUI

extension View {
    /// 「水彩小剧场」显示时请求这首歌的整首分析：缓存里有、或分析好了就交给舞台宿主，接着顺带分析队列里的下一首。
    /// 换歌、离开小剧场、舞台停下（减弱动态效果、省电档）时随 `.task` 一起取消；设置预览没有 `songID`，不分析。
    func theaterSongScript(
        songID: String?,
        songKey: String,
        enabled: Bool,
        model: ImmersiveTheaterStageModel
    ) -> some View {
        modifier(ImmersiveTheaterScriptLoader(songID: songID, songKey: songKey, enabled: enabled, model: model))
    }
}

private struct ImmersiveTheaterScriptLoader: ViewModifier {
    #if os(tvOS)
    @Environment(TVStore.self) private var store
    #else
    @Environment(AudioPlayerService.self) private var player
    #endif

    let songID: String?
    let songKey: String
    let enabled: Bool
    let model: ImmersiveTheaterStageModel

    private struct Demand: Equatable {
        var songID: String
        var songKey: String
    }

    func body(content: Content) -> some View {
        content.task(id: enabled ? songID.map { Demand(songID: $0, songKey: songKey) } : nil) {
            await load()
        }
    }

    @MainActor
    private func load() async {
        guard enabled, let songID, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        let key = songKey
        let service = SongScriptAnalysisService.shared
        if let current = await source(currentSongID: songID),
           let timeline = try? await service.timeline(for: current, lane: .current) {
            guard !Task.isCancelled else { return }
            model.attachScript(timeline, songKey: key)
        }
        guard !Task.isCancelled, !ProcessInfo.processInfo.isLowPowerModeEnabled,
              let next = await upcomingSource() else { return }
        _ = try? await service.timeline(for: next, lane: .upcoming)
    }

    @MainActor
    private func source(currentSongID songID: String) async -> SongScriptSource? {
        #if os(tvOS)
        return store.songScriptCurrentSong(songID: songID).flatMap { store.songScriptSource(for: $0) }
        #else
        guard let song = player.songScriptCurrentSong(songID: songID) else { return nil }
        return await player.songScriptSource(for: song)
        #endif
    }

    @MainActor
    private func upcomingSource() async -> SongScriptSource? {
        #if os(tvOS)
        return store.songScriptUpcomingSong().flatMap { store.songScriptSource(for: $0) }
        #else
        guard let song = player.songScriptUpcomingSong() else { return nil }
        return await player.songScriptSource(for: song)
        #endif
    }
}
