import Foundation
import PrimuseKit

/// 一首歌在远端的显示名，一次只问一次：Mac 刮削窗口打开时，搜索用的歌名和写回的文件名都可能要它。
@MainActor
final class RemoteDisplayNameLookup {
    private let sourceManager: SourceManager
    private var lookup: Task<String?, Never>?

    init(_ sourceManager: SourceManager) {
        self.sourceManager = sourceManager
    }

    func name(for song: Song) async -> String? {
        if let lookup { return await lookup.value }
        let manager = self.sourceManager
        let task = Task { try? await manager.remoteDisplayName(for: song) }
        lookup = task
        return await task.value
    }
}
