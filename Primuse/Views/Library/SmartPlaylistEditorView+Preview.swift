import Foundation
import PrimuseKit

/// 规则编辑器的预览什么时候重算(U10)。
/// - 歌曲模型在内存里:曲库的歌一改(`songMutationGenerationForMaintenance`)就重算,同以前。
/// - 不在内存里:那个代数不动,改看曲库目录的歌曲、成员与整体失效修订号 —— 放掉期间写进目录的改动
///   (服务器同步、Apple Music 资料库)预览也跟着重算,不停在打开编辑器那一刻。
@MainActor
enum SmartPlaylistPreviewRevision {
    static func librarySongs(_ library: MusicLibrary) -> UInt64 {
        guard !library.isReady, let revisions = library.catalogHost?.revisions else {
            return library.songMutationGenerationForMaintenance
        }
        var hasher = Hasher()
        hasher.combine(revisions.songs)
        hasher.combine(revisions.membership)
        hasher.combine(revisions.everything)
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }
}
