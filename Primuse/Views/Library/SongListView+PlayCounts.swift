import PrimuseKit
import SwiftUI

/// 内容、播放记录或旧 ID 的归属变化时，取消上一页的查询。
struct SongPlayCountRequest<Content: Equatable>: Equatable {
    let content: Content
    let history: UInt64
    let resolution: Int

    @MainActor
    init(_ content: Content) {
        self.content = content
        history = PlayHistoryStore.shared.playCountsVersion
        resolution = PlayHistoryStore.shared.resolutionRevision
    }
}

/// 仅保存这一页已物化的歌曲。计数返回后再推进排序版本，避免缓存查询完成前的顺序。
struct SongPlayCountPage {
    var counts: [String: Int] = [:]
    var revision: UInt64 = 0
}

extension View {
    @MainActor
    func songPlayCounts<Key: Equatable>(
        _ page: Binding<SongPlayCountPage>, for content: Key, when needed: Bool,
        songs: @escaping @MainActor () async -> [Song]?
    ) -> some View {
        task(id: needed ? SongPlayCountRequest(content) : nil) { @MainActor in
            guard needed, let rows = await songs(), !Task.isCancelled else { return }
            let ids = rows.prefix(LibraryScale.maxMaterializedRows).map(\.id)
            guard let stats = try? await PlayHistoryStore.shared.lifetimeStats(for: ids),
                  !Task.isCancelled else { return }
            let counts = stats.mapValues(\.playCount)
            guard counts != page.wrappedValue.counts else { return }
            page.wrappedValue = SongPlayCountPage(counts: counts, revision: page.wrappedValue.revision &+ 1)
        }
    }
}
