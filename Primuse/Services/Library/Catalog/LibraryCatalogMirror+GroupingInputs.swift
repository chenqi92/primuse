import Foundation
import PrimuseKit

extension LibraryCatalogMirror {
    /// `applyConfiguration` 里换分组输入的那一步。返回目录里的东西是不是变了(要不要整个通知一次)。
    ///
    /// - 目录就是按这份输入分的:只有仅歌单的歌变了时改那几行(`LibraryCatalog.reconcileCollectionOnlyKinds`);
    /// - 只换了文件夹标签:只重判那些文件夹里的歌(`LibraryCatalog.reclassifyTaggedFolders`),每批提交之后目录都是一致的,
    ///   读者照读实时目录。排着写入时让一让,下一圈接着判。`allowHeavyRebuild` 为 false(大库上的同步冲洗)时留到下一圈;
    /// - 其余:冻一份此刻的目录给读者,整库重建。
    func applyGroupingInputs(
        _ inputs: LibraryCatalogMirrorInputs, allowHeavyRebuild: Bool, startedDuringSyncFlush: Bool, catalog: LibraryCatalog
    ) throws -> Bool {
        let isAuthoritative = lock.withLock { () -> Bool in
            state.folderTagsAreWaiting = false
            return state.authoritative
        }
        if try catalog.adoptGroupingConfigurationIfCurrent(inputs.grouping) {
            var changed = false
            if let reconciled = try catalog.reconcileCollectionOnlyKinds() {
                environment.log("📚 collection-only kinds reconciled rows=\(reconciled.updatedRowids.count)")
                changed = true
            }
            return finishGroupingInputs(inputs, isAuthoritative: isAuthoritative) || changed
        }
        guard allowHeavyRebuild else {
            if isAuthoritative, try catalog.differsOnlyInFolderTags(from: inputs.grouping) {
                lock.withLock { state.folderTagsAreWaiting = true }
            } else {
                try freezeReadsOrMakeUnreadable(catalog)
            }
            return false
        }
        let isCancelled: @Sendable () -> Bool = { [self] in
            shouldCancelGroupingRebuild(target: inputs.grouping, startedDuringSyncFlush: startedDuringSyncFlush)
        }
        let rest: () -> Void = { [self] in
            restWhileInBackground { groupingRebuildIsWaitedOn(target: inputs.grouping) }
        }
        let startedAt = ProcessInfo.processInfo.systemUptime
        if isAuthoritative, let rows = try catalog.reclassifyTaggedFolders(
            to: inputs.grouping, isCancelled: isCancelled, restBetweenBatches: rest
        ) {
            let reconciled = try catalog.reconcileCollectionOnlyKinds() != nil
            environment.log(String(
                format: "📚 folder tags applied rows=%d ms=%.0f", rows, (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000
            ))
            let thawed = finishGroupingInputs(inputs, isAuthoritative: true)
            lock.withLock { state.statistics.folderTagPasses += 1 }
            return thawed || reconciled || rows > 0
        }
        try freezeReadsOrMakeUnreadable(catalog)
        try catalog.setGroupingConfiguration(inputs.grouping, isCancelled: isCancelled) {
            lock.withLock { state.statistics.groupingBatchProgress += 1 }
            rest()
        }
        guard isAuthoritative else {
            lock.withLock { state.appliedInputs = inputs }
            return false
        }
        noteReleaseCategoryState(catalog)
        lock.withLock { state.statistics.groupingRebuilds += 1 }
        _ = finishGroupingInputs(inputs, isAuthoritative: true)
        return true
    }

    /// 目录已经是按这份输入分的了:记下来,冻着的视图放掉、恢复可读。返回读者是不是刚从冻结视图换回实时目录。
    private func finishGroupingInputs(_ inputs: LibraryCatalogMirrorInputs, isAuthoritative: Bool) -> Bool {
        lock.withLock { state.appliedInputs = inputs }
        guard isAuthoritative else { return false }
        let wasFrozen = readsAreFrozen
        if wasFrozen { releaseFrozenView(reason: "configuration") }
        setReadable(true)
        return wasFrozen
    }

    /// 目录里的歌此刻是按哪些「不放进资料库」的标签列的;没有这种标签时 nil。
    ///
    /// 按 id 取一首歌「看不看得见」跟着它走,和各个列表一起换:标签刚改、目录还没判完的那一会儿,列表里还列着的歌照样点得开。
    /// 刚启动、还没核对过输入时按手上的输入答(目录上次就是按它分的)。
    var shownExclusions: SpokenWordFolderRules? {
        guard let rules = lock.withLock({ (state.appliedInputs ?? state.inputs)?.grouping.classification.folderRules }),
              rules.hasExclusions else { return nil }
        return rules
    }
}
