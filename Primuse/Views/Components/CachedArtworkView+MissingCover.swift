import Foundation
import PrimuseKit

/// 歌记着的封面存在本机、那个文件却没了:先用本机别处的那一份,再去找回来(见 `recoverMissingCover`)。
/// 不去问音乐源:文件名是封面库自己起的,源里没有。
extension CachedArtworkView {
    struct MissingCover: Sendable {
        let data: Data
        /// 先顶着的:不进内存缓存,下次露面再看原图回来没有。
        let isStandIn: Bool
    }

    #if DEBUG
    /// 测试:换成用临时曲库的那一份。
    static var missingCoverServiceForTesting: MetadataBackfillService?
    #endif

    /// - Parameter copyIsEnough: 列表、网格里的小图。iCloud 送来的那份缩小过的就够清楚,不再为它读文件。
    nonisolated static func missingCover(
        named reference: String, songID: String?, sourceID: String?, filePath: String?, fileFormat: AudioFormat?,
        sourceManager: SourceManager, copyIsEnough: Bool
    ) async -> MissingCover? {
        let copy = MetadataAssetStore.shared.localCopy(ofMissingCover: reference, songID: songID)
        if let copy, copy.isOriginal || copyIsEnough { return MissingCover(data: copy.data, isStandIn: false) }
        let standIn = copy.map { MissingCover(data: $0.data, isStandIn: true) }
        guard let songID, !songID.isEmpty else { return standIn }
        switch await missingCoverService().recoverMissingCover(
            named: reference, songID: songID, sourceID: sourceID, isExplicit: MissingCoverRequest.isExplicit
        ) {
        case .found(let data):
            return MissingCover(data: data, isStandIn: false)
        case .unavailable:
            return standIn
        case .notInLibrary:
            // 投放进来的、刚从曲库里移走的歌:有离线文件就看里面的封面。用户自己挑的那张不拿别的顶替。
            guard StoredArtworkOrigin.resolve(reference) != .selected,
                  let data = await loadFromSource(
                    ref: nil, songID: songID, sourceID: sourceID, filePath: filePath, fileFormat: fileFormat,
                    sourceManager: sourceManager, purpose: .thumbnail
                  ) else { return standIn }
            return MissingCover(data: data, isStandIn: false)
        }
    }

    @MainActor private static func missingCoverService() -> MetadataBackfillService {
        #if DEBUG
        if let missingCoverServiceForTesting { return missingCoverServiceForTesting }
        #endif
        return AppServices.shared.metadataBackfill
    }

    /// 别的歌把同一张图读回来了:这里还空着的也跟着显示。
    nonisolated static func announcesCover(_ reference: String?, in note: Notification) -> Bool {
        guard let reference, !reference.isEmpty else { return false }
        return (note.userInfo?["tokens"] as? [String])?.contains(reference) == true
    }

    // MARK: - 诊断日志

    nonisolated static func logCoverMiss(
        songID: String?, sourceID: String?, ref: String?, filePath: String?, ignoredFolderCover: Bool
    ) async {
        guard FileLogger.isDiagnosticModeActive, !Task.isCancelled else { return }
        let label = await diagnosticSongLabel(songID)
        plog(
            "🖼️ cover miss song=\(label) source=\(sourceID ?? "-") ref=\(ref ?? "nil") "
                + "file=\(filePath.map { ($0 as NSString).lastPathComponent } ?? "-") "
                + "ignoredFolderCover=\(ignoredFolderCover)"
        )
    }

    nonisolated static func logCoverRejected(_ data: Data, songID: String?, sourceID: String?, ref: String?) async {
        guard FileLogger.isDiagnosticModeActive else { return }
        let label = await diagnosticSongLabel(songID)
        plog(
            "🖼️ cover rejected song=\(label) source=\(sourceID ?? "-") ref=\(ref ?? "nil") "
                + ArtworkImageCompatibility.diagnosticSummary(data)
        )
    }

    /// 诊断日志里标一首歌:ID 前段加歌名,用户说「这首没封面」时按歌名就能在日志里找到。
    nonisolated static func diagnosticSongLabel(_ songID: String?) async -> String {
        guard let songID, !songID.isEmpty else { return "-" }
        let title = await MainActor.run {
            AppServices.shared.musicLibrary.unobservedVisibleSong(id: songID)?.title
        }
        return "\(songID.prefix(12))「\(title ?? "?")」"
    }
}
