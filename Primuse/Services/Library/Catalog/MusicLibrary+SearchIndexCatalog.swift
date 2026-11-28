import Foundation
import PrimuseKit

// MARK: - 搜索索引欠着的准备,歌曲模型不在内存里时从曲库目录做(C3)

/// DL5 之后,搜索索引欠着准备而歌曲模型不在内存里时仍要占用、把模型装回来(准备要整库的 `[Song]`);在从不装模型的会话里,
/// 这一次准备就一直等着一个装着模型的后台窗口,其间改过的歌在搜索里一直是旧的。现在先从曲库目录准备
/// (`LibrarySearchIndex.prepare(fromCatalog:…)`),做出来的索引与装着模型时的相同;目录此刻答不了才照旧占用。
/// 在文件所在的目录:`MusicLibrary.swift` 用到它,tvOS 编译这个目录。
extension MusicLibrary {
    #if DEBUG
    /// 测试:当作目录答不了(看占用那一支)。
    nonisolated(unsafe) static var searchIndexCatalogUnavailableForTesting = false
    #endif

    /// 搜索索引欠着准备、歌曲模型不在内存里(`prepareSearchIndexIfNeeded` 的那一支):
    /// - 不欠:nil。
    /// - 计时挂起之后才到点:与 DL5 一样先等 `suspendedTimerResumeGrace`,场景回来取消就什么都不做(`dropped`)。
    /// - 从曲库目录准备,不装模型:做完(`without the song model`)、被取消(`dropped`)、写搜索库出错(`failed`)都返回 nil ——
    ///   后两种标记照旧欠着,下一次再来;写不进的搜索库装了模型也写不进,不为它装。
    /// - 目录此刻答不了(没有目录、不再跟写、整份替换没跟上、路上的写 5 秒内没确认、读的途中目录冻结或重新对账、目录里有本机
    ///   移除的歌):照旧占用、装回来做,日志的理由里带上目录答不了的原因。「答不了」从不当成「没有」:不删一行、不标成做完。
    /// 返回的占用由调用方在准备做完之后结束。
    func prepareOwedSearchIndexOutsideTheModel(
        timer: BackgroundMaintenanceTimer?, defaults: UserDefaults, index: LibrarySearchIndex = .shared
    ) async -> SongModelHold? {
        guard LibrarySearchIndex.hasPendingPreparation(defaults: defaults) else { return nil }
        guard await searchIndexTimerMayProceed(timer, defaults: defaults) else { return nil }
        var catalogReason: String?
        if !isReady {
            switch await prepareSearchIndexFromTheCatalog(defaults: defaults, index: index) {
            case .notOwed, .recovered, .reconciled, .failed, .cancelled:
                return nil
            case .cannotAnswer(let reason):
                catalogReason = reason
            }
            guard !Task.isCancelled else { return nil }
        }
        return await holdSongModelForOwedSearchIndexPreparation(timer: nil, defaults: defaults, catalogReason: catalogReason)
    }

    /// 从曲库目录做一次欠着的准备,记一行结果。目录答不了的那一种不在这里记(占用的那一行带着原因)。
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
    ///
    /// 「目录此刻答得了」与按 id 读目录同一个条件(`LibraryCatalogHost.songLookup`:跟上了旧库、在跟写、没有等着跟上的整份
    /// 替换),再加上没有冻着读者(整库重建分组、对账期间读者读的是冻结前的快照,不能当成此刻的目录)。连续段记号是镜像的
    /// 冻结、不可读、对账、导入、分组重建、出错这几样的次数之和,任何一样发生过一次它就变。
    /// 本机移除的判法与整库导出相同(`deviceExclusionCheck`),各源的身份前缀在这里按目录里的源一次解析好。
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
