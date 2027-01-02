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
        _ ids: [String], sourceID: String, keptRetainedIDs: Set<String>, isFinal: Bool, prepared: IncomingRowsBase? = nil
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
        } else if let prepared {
            base = prepared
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

    /// 同 `removingConfirmedGoneRows`（不是收尾的一批），要删的行先在主线程外读好：读连接被整库的读占满时，在主线程上读要
    /// 排队等，界面和扫描的进展都跟着停。读完 `fence` 还成立，曲库、目录、歌单成员都没变，才在同一轮主线程里落地。
    /// nil：读的这会儿变了或者没读出来，什么都没动，调用方等目录安定后再来；false：同 `removingConfirmedGoneRows`。
    func removingConfirmedGoneRowsReadOffMain(
        _ ids: [String], sourceID: String, keptRetainedIDs: Set<String>, fence: @MainActor () throws -> Void
    ) async throws -> Bool? {
        guard let token = authoritativeServerSyncReadToken(), let catalog = catalogHost?.mirror.caughtUpCatalog else { return nil }
        let membership = playlistMembershipRevision
        let members = manualPlaylistMemberIDs(among: Set(ids))
        let read = await Task.detached(priority: .utility) {
            try? IncomingRowsBase(removing: ids, oneVersionOf: catalog, members: members)
        }.value
        #if DEBUG
        if let pause = Self.incomingRowsReadDidFinishForTesting { await pause() }
        #endif
        try fence()
        guard let read, membership == playlistMembershipRevision, authoritativeServerSyncReadToken() == token,
              incomingRowsBlocker(read) == nil else { return nil }
        return removingConfirmedGoneRows(
            ids, sourceID: sourceID, keptRetainedIDs: keptRetainedIDs, isFinal: false, prepared: read
        )
    }
}

// MARK: - 成批删除期间压着跟曲库走的整库读

extension MusicLibrary {
    /// 扫描收尾正在一批接一批地删。每删一批曲库都变一次，跟着它走的整库读（歌单占位找候选、分类集合、各项计数、收听记录重新
    /// 归类、「保持离线」对账）一趟几秒到十几秒，批批都跑会占满读连接、日志收不回来，扫描自己反而停住：都等删完再做一次。
    /// 每一批自己的改动（歌单成员、每源歌数、有声内容的 id、缓存清理）照常当场落地。
    var isRemovingInBulk: Bool { (catalogHost?.bulkRemovals ?? 0) > 0 }

    func beginBulkRemoval() {
        catalogHost?.bulkRemovals += 1
    }

    /// 删完、出错、取消都要调，与 `beginBulkRemoval` 成对；最后一趟结束时补上压着的那几样。
    func endBulkRemoval() {
        guard let host = catalogHost, host.bulkRemovals > 0 else { return }
        host.bulkRemovals -= 1
        guard host.bulkRemovals == 0 else { return }
        visibleSongCollectionRevision &+= 1
        requestLibraryIndexMaintenance(.deferredIncremental, rebuildDerivedCollections: false)
        schedulePlaylistPendingResolution()
        scheduleCarriedMarksResolution()
        PlayHistoryStore.shared.refreshClassification(library: self)
        if sourceCountLedger.recountWanted { requestSourceCountRecount() }
        LibraryCountsModel.catchUpAfterBulkRemoval(on: host)
    }
}
