#if os(iOS)
import SwiftUI

/// 封面流两侧跟着播放队列走。只在这一层读队列的几个修订号，队列变了才叫一次刷新，
/// 全屏页本身不因为队列里的每次改动重算。
struct ImmersiveQueueObserver: View {
    @Environment(AudioPlayerService.self) private var player
    let onChange: () -> Void

    private var revision: [Int] {
        [
            player.queueGeneration,
            player.queueEntries.count,
            player.currentIndex,
            player.shuffleEnabled ? 1 : 0,
            player.shufflePosition,
        ]
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: revision) { _, _ in onChange() }
    }
}

/// Keeps `library.songs` observation out of the full-screen root view.
struct ImmersiveLibraryCountObserver: View {
    @Environment(MusicLibrary.self) private var library
    let onCountChange: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: libraryCountToken) { _, _ in onCountChange() }
    }

    /// 曲库首数变了就变:目录可读时跟目录的成员修订号,否则用曲库总首数。
    private var libraryCountToken: String {
        if let host = library.catalogHost, host.revisions.isReadable {
            return "catalog-\(host.revisions.membership)"
        }
        return "count-\(library.totalSongCount)"
    }
}
#endif
