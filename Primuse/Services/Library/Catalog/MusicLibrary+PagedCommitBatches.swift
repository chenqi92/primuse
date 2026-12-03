import Foundation
import PrimuseKit

// MARK: - 分页收尾提交里「确认过已经没了」的行,按 id 成批删除

extension MusicLibrary.IncomingRowsBase {
    /// 要删的行按 id 读:一个目录版本里按库内顺序读出这些行(带行号);要删的歌被手动歌单引用时,连同另一份的候选一起读
    /// (同「要剪枝的一批」那一份,只是要删的 id 由调用方给定,不再从「不在留下的集合里」推出来)。在主线程上调,每次至多一批。
    init(removing ids: [String], oneVersionOf catalog: LibraryCatalog, members: Set<String>) throws {
        let read = try catalog.readingOneVersion { version -> MusicLibrary.IncomingRowsBase in
            var base = MusicLibrary.IncomingRowsBase()
            var found: [(rowid: Int32, song: Song)] = []
            var start = 0
            while start < ids.count {
                let end = min(ids.count, start + LibraryScale.maxMaterializedRows)
                found += try version.songsInLibraryOrder(ids: Array(ids[start..<end]))
                start = end
            }
            for (rowid, song) in found { base.rowids[song.id] = rowid }
            base.removed = found.sorted { $0.rowid < $1.rowid }.map(\.song)
            let referenced = base.removed.filter { members.contains($0.id) }
            guard !referenced.isEmpty else { return base }
            let keys = Set(referenced.map { MusicLibrary.coarseTitleKey($0.title) }.filter { !$0.isEmpty })
            base.siblingKeys = keys
            guard !keys.isEmpty else {
                base.siblingCandidates = []
                return base
            }
            let subjects = referenced.map { PlaylistEntryMatcher.subject(of: $0) }
            guard let candidates = try version.siblingCandidates(
                for: subjects, coarseTitleKey: MusicLibrary.coarseTitleKey, excludingIDs: Set(ids)
            ) else {
                throw LibraryCatalogReaderError.unavailable
            }
            base.siblingCandidates = candidates
            return base
        }
        self = read.value
    }
}

extension MusicLibrary {
    /// 分页收尾确认过已经从服务端目录消失的这些 id 的行,按与整源剪枝相同的落地步骤删掉(歌单成员换到另一份或留置灰占位、
    /// 带走的标记、最近播放与歌单清理、通知、替换令牌)。`ids` 为空时只做收尾那一步:本机保留的行按「不在 `keptRetainedIDs`
    /// 里」丢掉、发「目录已剪枝」的通知、立即维护索引(`isFinal`)。
    ///
    /// 读不出来、目录不能这样答就什么都不动并返回 false,「答不了」不当成「没有要删的」。调用方在这之前已等目录确认过所有写入。
    func removingConfirmedGoneRows(
        _ ids: [String], sourceID: String, keptRetainedIDs: Set<String>, isFinal: Bool
    ) -> Bool {
        guard appliesIncomingSongsWithoutTheModel, hasAuthoritativeCatalog, let host = catalogHost,
              host.pendingWrites.pendingCount == 0, host.pendingWrites.answersLikeMemory,
              !host.mirror.readsAreFrozen, let catalog = host.mirror.caughtUpCatalog, !catalog.isFrozenView else {
            return false
        }
        let batch = IncomingSongBatch(
            rows: [], affectedSourceIDs: [sourceID], notifyRemovals: true, pruneMissingSongs: true,
            authoritativeIncomingIDs: keptRetainedIDs, mergeServerCatalogRows: false,
            indexMaintenance: isFinal ? .immediate : .deferredIncremental, derivedFieldsArePrepared: false
        )
        var base: IncomingRowsBase
        if ids.isEmpty {
            base = IncomingRowsBase()
        } else {
            do {
                base = try IncomingRowsBase(removing: ids, oneVersionOf: catalog, members: manualPlaylistMemberIDs())
            } catch {
                noteCatalogByIDReadFailure(error)
                noteIncomingRowsRefusal("the catalog cannot answer the confirmed removals", batch)
                return false
            }
        }
        // 只删这个源的、按本机移除表筛过的行,与整源剪枝同一口径。
        base.removed = base.removed.filter { $0.sourceID == sourceID && admittedOutsideTheModel($0) != nil }
        if let why = incomingRowsBlocker(base) {
            noteIncomingRowsRefusal(why, batch)
            return false
        }
        commitIncomingRows(batch, admission: incomingAdmission(batch), base: base, started: ContinuousClock.now)
        return true
    }
}
