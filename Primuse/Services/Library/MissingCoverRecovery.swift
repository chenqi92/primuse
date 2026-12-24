import Foundation
import PrimuseKit

/// 把不在本机了的封面找回来要用到的(见 `MetadataBackfillService.recoverMissingCover`)。
@MainActor
final class MissingCoverRecovery {
    /// 从歌曲自己的文件里读封面:轮到谁读、试过没成的什么时候再试。
    let lane = MissingCoverRecoveryLane()

    /// 用户给这首歌换过封面时记下的那一张。测试换掉。
    var chosenCover: @MainActor (_ songID: String) -> SongTagEditCover? = {
        SongTagEditStore.shared.entries[$0]?[.cover]?.cover
    }
    /// 换过封面的歌。
    var songsWithChosenCovers: @MainActor () -> Set<String> = {
        Set(SongTagEditStore.shared.entries.values.lazy.filter { $0[.cover] != nil }.map(\.songID))
    }
    /// 用户挑的封面不在本机时,从 iCloud 单独取它缩小过的那一份;云端也没有时是 nil。
    var downloadChosenCover: @MainActor @Sendable (_ contentID: String) async throws -> Data? = {
        try await AppServices.shared.cloudSync.chosenCover(contentID: $0)
    }

    /// 哪儿都找不回来的,攒一小会儿一起从歌上摘掉(键是歌曲 id)。
    var unrecoverable: [String: MusicLibrary.UnrecoverableCover] = [:]
    var dropping: Task<Void, Never>?
}

/// 是谁在要这张封面。
enum MissingCoverRequest {
    /// 用户点的「下载全部封面和歌词」:不受露面时那几样条件限制,之前没读成的也再试一次。
    @TaskLocal static var isExplicit = false
}
