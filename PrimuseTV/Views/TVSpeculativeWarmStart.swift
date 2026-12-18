#if os(tvOS)
import PrimuseKit
import SwiftUI

/// tvOS 焦点驻留驱动的首播投机预热（Speculative Warm-Start）：
/// 焦点在首页播放键、专辑/艺人/歌单/有声书详情页播放主按钮或直点即播卡片上稳定驻留后，
/// 仅对局域网协议、NAS 与自托管音乐/有声书服务器静默预热首曲头尾字节与流地址；
/// 全部公有云盘、OpenList、S3 与系统流媒体严格跳过。
enum TVSpeculativeWarmStartCoordinator {
    static let cardDwellMilliseconds = 650
    private static let gate = TVSpeculativeWarmStartGate()

    @MainActor
    static func warmIfAllowed(songID: String?, in store: TVStore) async {
        guard let songID, let song = store.playableSong(id: songID),
              let source = store.sourcesStore.source(id: song.sourceID),
              TVSpeculativeWarmStartPolicy.allowsSpeculativeWarmStart(for: source.type),
              !song.isStreamDescriptor,
              !song.isDiscImageTrack else {
            return
        }
        let seedKey = TVPlaybackPrefetchStore.key(for: song)
        if TVPlaybackPrefetchStore.shared.seed(for: seedKey) != nil {
            return
        }
        guard gate.tryAcquire(key: seedKey) else { return }

        // 若当前没有正在播放，作为 rank 0 预热流地址与前段字节；
        // 若正在播放其他曲目，保留当前下一首位置不顶掉 PreparedStream，仅将候选曲目作为次席预热头尾块。
        if store.isPlaying, let activeID = store.currentSongID, let activeSong = store.playableSong(id: activeID) {
            if activeSong.id == song.id { return }
            await store.coordinator.prefetchUpcoming([activeSong, song])
        } else {
            await store.coordinator.prefetchUpcoming([song])
        }
        if Task.isCancelled {
            gate.release(key: seedKey)
        }
    }
}

private struct TVSpeculativeWarmStartModifier: ViewModifier {
    @Environment(TVStore.self) private var store
    let songID: String?
    let active: Bool
    let dwellMilliseconds: Int

    func body(content: Content) -> some View {
        content.task(id: active ? songID : nil) {
            guard active, let songID else { return }
            do {
                try await Task.sleep(for: .milliseconds(max(120, dwellMilliseconds)))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await TVSpeculativeWarmStartCoordinator.warmIfAllowed(songID: songID, in: store)
        }
    }
}

private struct TVFocusedSpeculativeWarmStartModifier: ViewModifier {
    @Environment(TVStore.self) private var store
    let dwellMilliseconds: Int
    let resolveSongID: @MainActor (TVStore) -> String?
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .focused($isFocused)
            .task(id: isFocused) {
                guard isFocused else { return }
                do {
                    try await Task.sleep(for: .milliseconds(max(120, dwellMilliseconds)))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                let targetID = resolveSongID(store)
                await TVSpeculativeWarmStartCoordinator.warmIfAllowed(songID: targetID, in: store)
            }
    }
}

private struct TVLazySpeculativeWarmStartModifier: ViewModifier {
    @Environment(TVStore.self) private var store
    let key: String
    let active: Bool
    let dwellMilliseconds: Int
    let resolveSongID: @MainActor (TVStore) -> String?

    func body(content: Content) -> some View {
        content.task(id: active ? key : nil) {
            guard active, !key.isEmpty else { return }
            do {
                try await Task.sleep(for: .milliseconds(max(120, dwellMilliseconds)))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            let songID = resolveSongID(store)
            await TVSpeculativeWarmStartCoordinator.warmIfAllowed(songID: songID, in: store)
        }
    }
}

extension View {
    func tvSpeculativeWarmStart(
        songID: String?,
        active: Bool,
        dwellMilliseconds: Int = TVSpeculativeWarmStartPolicy.dwellDurationMilliseconds
    ) -> some View {
        modifier(TVSpeculativeWarmStartModifier(songID: songID, active: active, dwellMilliseconds: dwellMilliseconds))
    }

    func tvSpeculativeWarmStart(
        key: String,
        active: Bool,
        dwellMilliseconds: Int = TVSpeculativeWarmStartPolicy.dwellDurationMilliseconds,
        resolveSongID: @escaping @MainActor (TVStore) -> String?
    ) -> some View {
        modifier(TVLazySpeculativeWarmStartModifier(
            key: key, active: active, dwellMilliseconds: dwellMilliseconds, resolveSongID: resolveSongID
        ))
    }

    func tvFocusedSpeculativeWarmStart(
        dwellMilliseconds: Int = TVSpeculativeWarmStartPolicy.dwellDurationMilliseconds,
        _ resolveSongID: @escaping @MainActor (TVStore) -> String?
    ) -> some View {
        modifier(TVFocusedSpeculativeWarmStartModifier(dwellMilliseconds: dwellMilliseconds, resolveSongID: resolveSongID))
    }
}
#endif
