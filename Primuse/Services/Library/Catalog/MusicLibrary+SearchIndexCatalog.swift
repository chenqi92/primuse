import Foundation
import PrimuseKit

// MARK: - 搜索索引欠着的准备经曲库目录执行(C3)

extension MusicLibrary {
    #if DEBUG
    /// 测试:模拟曲库目录暂不可答搜索索引准备。
    nonisolated(unsafe) static var searchIndexCatalogUnavailableForTesting = false
    #endif

    /// 搜索索引欠着准备时从曲库目录准备:
    /// - 计时挂起之后才到点:先等 `suspendedTimerResumeGrace`,场景回来取消就什么都不做(`dropped`)。
    /// - 从曲库目录准备:做完(`without the song model`)、被取消(`dropped`)、写搜索库出错(`failed`)或目录暂不可答(`deferred`)均保留待办标记至下次。
    func prepareOwedSearchIndexOutsideTheModel(
        timer: BackgroundMaintenanceTimer?, defaults: UserDefaults, index: LibrarySearchIndex = .shared
    ) async {
        guard LibrarySearchIndex.hasPendingPreparation(defaults: defaults) else { return }
        guard await searchIndexTimerMayProceed(timer, defaults: defaults) else { return }
        switch await prepareSearchIndexFromTheCatalog(defaults: defaults, index: index) {
        case .notOwed, .recovered, .reconciled, .failed, .cancelled:
            return
        case .cannotAnswer(let reason):
            Self.noteLaunchMaintenance(.searchIndex, "deferred", detail: "reason=the catalog cannot answer: \(reason)")
        }
    }

    /// 从曲库目录做一次欠着的准备,记一行结果。
    func prepareSearchIndexFromTheCatalog(
        defaults: UserDefaults, index: LibrarySearchIndex = .shared
    ) async -> LibrarySearchIndex.CatalogPreparationOutcome {
        #if DEBUG
        if Self.searchIndexCatalogUnavailableForTesting { return .cannotAnswer("unavailable for testing") }
        #endif
        guard let source = searchIndexCatalogSource() else { return .cannotAnswer("this library has no catalog") }
        let generation = LibrarySearchIndex.pendingPreparationGeneration(defaults: defaults)
        let started = ContinuousClock.now
        let outcome = await index.prepare(fromCatalog: source, sourceTypes: searchSources?.typesByID ?? [:])
        let milliseconds = Int((ContinuousClock.now - started) / .milliseconds(1))
        switch outcome {
        case .recovered(let changed, let removed):
            Self.noteLaunchMaintenance(.searchIndex, "without the song model", detail: "mode=feed generation=\(generation) "
                + "changed=\(changed) removed=\(removed) ms=\(milliseconds)")
        case .reconciled(let songs, let removed):
            Self.noteLaunchMaintenance(.searchIndex, "without the song model", detail: "mode=full generation=\(generation) "
                + "songs=\(songs) removed=\(removed) ms=\(milliseconds)")
        case .cancelled:
            Self.noteLaunchMaintenance(.searchIndex, "dropped", detail: "reason=cancelled during the catalog preparation; "
                + "the preparation stays owed ms=\(milliseconds)")
        case .failed(let reason):
            Self.noteLaunchMaintenance(.searchIndex, "failed", detail: "reason=\(reason); the preparation stays owed")
        case .notOwed, .cannotAnswer:
            break
        }
        return outcome
    }

    /// 搜索索引从曲库目录准备时的读法。这个库不带目录时 nil。
    func searchIndexCatalogSource() -> LibrarySearchCatalogSource? {
        guard let host = catalogHost else { return nil }
        let mirror = host.mirror
        let writes = host.pendingWrites
        let exclusions = deviceLocalExcludedSongIdentities
        var prefixes: [String: String] = [:]
        if !exclusions.isEmpty {
            guard let counts = try? host.songLookup()?.catalog.songCountsBySource(.everything) else { return nil }
            for sourceID in counts.keys { prefixes[sourceID] = sourceIdentityResolver?(sourceID) }
        }
        return LibrarySearchCatalogSource(
            catalog: { [weak mirror] in
                guard let mirror, writes.answersLikeMemory, !mirror.readsAreFrozen,
                      let catalog = mirror.caughtUpCatalog, !catalog.isFrozenView else { return nil }
                let statistics = mirror.statistics
                let spell = statistics.frozenReads + statistics.unreadableSpells + statistics.resyncs
                    + statistics.importRuns + statistics.groupingRebuilds + statistics.failures
                return (catalog, spell)
            },
            acknowledgeWrites: {
                await writes.waitUntilAcknowledged(through: writes.lastSequence, timeout: .seconds(5))
            },
            isExcluded: Self.deviceExclusionCheck(exclusions: exclusions, prefixes: prefixes)
        )
    }
}
