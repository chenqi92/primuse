import Foundation
import PrimuseKit

// MARK: - 一轮文件走查的收尾直接经曲库目录落地(S7f)

extension MusicLibrary {
    static var scanPruneRemovalLimit: Int {
        #if DEBUG
        if let limit = scanPruneRemovalLimitForTesting { return limit }
        #endif
        return 50_000
    }

    #if DEBUG
    /// 测试:把上限调小,验证超过上限时的保护分支。
    static var scanPruneRemovalLimitForTesting: Int?
    #endif

    /// 扫描收尾那一次提交事先读好的那一份(不剪枝时只读交来的行,同只合并的一批);nil:目录跟不上、答不了或要删的超过上限。
    func prepareScanCommitWithoutTheModel(
        _ prepared: PreparedIncomingSongs, sourceID: String, prunes: Bool, authoritativeIncomingIDs: Set<String>?,
        mergeServerCatalogRows: Bool = false
    ) async -> IncomingSongsPreparation? {
        guard appliesIncomingSongsWithoutTheModel, let writes = catalogHost?.pendingWrites else { return nil }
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

    /// 扫描收尾清断点之前确认改动落盘。
    func persistIncrementalWithoutWaitingForTheModel() async -> Result<Void, AppleTVTransferFailure> {
        guard rowWritesWithoutTheModel != nil else { return await persistIncrementalNowAndWait() }
        guard !Task.isCancelled else { return .failure(.cancelled) }
        await waitForSourceRemoval()
        flushPendingAssetReferencePatches()
        guard await flushIncrementalSongStore() else { return .failure(.snapshotPreparationFailed) }
        return .success(())
    }

    /// 扫描收尾要的「这个源此刻在库里有几首」:从目录与在途写入覆盖层读取。
    /// 目录答不了、或者有这台设备移除了的歌时 nil —— 答不了,调用方按「有变化」算。
    func scanSongCount(forSourceID sourceID: String) -> Int? {
        // 每入库一批就问一次(主线程):从每源歌数账本答,不整表聚合;账本没有值时 nil(调用方照旧往下问)。
        guard deviceLocalExcludedSongIdentities.isEmpty, let counts = ledgerSongCountsBySourceID() else { return nil }
        return counts[sourceID] ?? 0
    }
}
