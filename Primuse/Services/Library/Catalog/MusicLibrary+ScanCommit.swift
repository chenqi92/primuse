import Foundation
import PrimuseKit

// MARK: - 一轮文件走查的收尾在歌曲模型不在内存里时落地(S7f)

/// 文件走查收尾的那一次提交(还没提交过的改动行 + 按这一轮遇到的歌剪枝)在歌曲模型不在内存里时,走 S7a 给要剪枝的一批
/// 事先读好的那一条路(`prepareIncomingSongsWithoutTheModel` / `applyPreparedIncomingSongs`):路上的写都被目录确认之后,
/// 在目录的一个版本里读交来的行、这个源里不在「留下的 id」中的(按 id 一列流式算,只留要删的)、要删的行与歌单成员的
/// 另一份候选;落地时(同一轮主线程里)曲库、目录与读的那一刻一点没变才用,改动与模型在内存里时 `addSongs` 落地的相同。
///
/// 两处与 Apple Music 的刷新不同:
/// - 扫描刚提交完一大批,目录常常落后几十秒(规模探针:10 万首的首扫之后约 40 秒)。先等目录确认 —— 五秒一段地等,
///   半分钟之内有进展就接着等,最多五分钟(同 S7b 补读那一批的等法);等不到就照原来那样等模型。
/// - 一个源一次少掉上万首是常事(移掉一个大文件夹),要删的行至多物化 `scanPruneRemovalLimit` 首(5 万首约 50–100 MB,
///   读完落地即放,实测见 P3-design 20aa);更多照原来那样等模型 —— 从不拿残缺的 id 表剪枝。
/// 在 `Catalog/`:tvOS 编译这个目录(那里没有放掉模型这回事,这条路走不到)。
extension MusicLibrary {
    static var scanPruneRemovalLimit: Int {
        #if DEBUG
        if let limit = scanPruneRemovalLimitForTesting { return limit }
        #endif
        return 50_000
    }

    #if DEBUG
    /// 测试:把上限调小,不用真删上万首也走得到「多过上限照旧等模型」那一支。
    static var scanPruneRemovalLimitForTesting: Int?
    #endif

    /// 扫描收尾那一次提交事先读好的那一份(不剪枝时只读交来的行,同只合并的一批);nil:此刻不这样做(模型在内存里、目录
    /// 跟不上、答不了、要删的太多),调用方照原来那样等模型装好再 `addSongs`。
    func prepareScanCommitWithoutTheModel(
        _ prepared: PreparedIncomingSongs, sourceID: String, prunes: Bool, authoritativeIncomingIDs: Set<String>?,
        mergeServerCatalogRows: Bool = false
    ) async -> IncomingSongsPreparation? {
        guard readiness == .preparing, !songModelAnswersFromMemory, appliesIncomingSongsWithoutTheModel,
              let writes = catalogHost?.pendingWrites else { return nil }
        let deadline = ContinuousClock.now + .seconds(300)
        var inFlight = writes.pendingCount
        var lastProgress = ContinuousClock.now
        let started = ContinuousClock.now
        while writes.pendingCount > 0, ContinuousClock.now < deadline, appliesIncomingSongsWithoutTheModel {
            if await writes.waitUntilAcknowledged(through: writes.lastSequence, timeout: .seconds(5)) { break }
            let now = writes.pendingCount
            if now < inFlight {
                inFlight = now
                lastProgress = ContinuousClock.now
            } else if ContinuousClock.now - lastProgress >= .seconds(30) {
                break
            }
        }
        let waited = Int((ContinuousClock.now - started) / .milliseconds(1))
        if waited > 50 { plog("🧠 S7f: scan commit waited for the catalog ms=\(waited) inFlight=\(writes.pendingCount)") }
        return await prepareIncomingSongsWithoutTheModel(
            prepared, affectedSourceIDs: [sourceID], notifyRemovals: true, pruneMissingSongs: prunes,
            authoritativeIncomingIDs: authoritativeIncomingIDs, mergeServerCatalogRows: mergeServerCatalogRows,
            indexMaintenance: .immediate, removalLimit: Self.scanPruneRemovalLimit
        )
    }

    /// 同 `persistIncrementalNowAndWait`(扫描收尾清断点之前要确认改动落了盘),歌曲模型不在内存里而按 id 的写落得了时不等模型:
    /// 那一句 `whenReady` 只为等旧库的句柄随发布装入,放掉之后、不装模型的启动都已经发布了小状态,句柄在;资源补丁照常落地,
    /// 再等旧库的写链走完(要整份恢复时它本来就不在模型不在时做,照旧报失败)。模型在内存里、或者这时不能按 id 写时照原样。
    func persistIncrementalWithoutWaitingForTheModel() async -> Result<Void, AppleTVTransferFailure> {
        guard !isReady, rowWritesWithoutTheModel != nil else { return await persistIncrementalNowAndWait() }
        guard !Task.isCancelled else { return .failure(.cancelled) }
        await waitForSourceRemoval()
        flushPendingAssetReferencePatches()
        guard await flushIncrementalSongStore() else { return .failure(.snapshotPreparationFailed) }
        return .success(())
    }

    /// 扫描收尾要的「这个源此刻在库里有几首」:模型在内存里时同 `exactSongCount`;不在时按源的数从目录来(路上的写算在内)。
    /// 目录答不了、或者有这台设备移除了的歌(目录里可能还留着,数组里没有)时 nil —— 答不了,调用方按「有变化」算。
    func scanSongCount(forSourceID sourceID: String) -> Int? {
        if songModelAnswersFromMemory { return exactSongCount(forSourceID: sourceID) }
        guard deviceLocalExcludedSongIdentities.isEmpty, let lookup = lookupOutsideTheModel,
              let counts = try? lookup.songCountsBySource() else { return nil }
        return counts[sourceID] ?? 0
    }
}
