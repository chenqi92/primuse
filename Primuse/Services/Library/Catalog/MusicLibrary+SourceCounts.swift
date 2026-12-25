import Foundation
import PrimuseKit

extension LibraryCatalogSongLookup {
    /// 按源的总数(含停用源,路上的改动算在内,同 `songCountsBySource()`)与可播放数(只算启用的源,
    /// 不含路上的改动,同目录的可播放范围查询),一次 `GROUP BY` 读完:没有路上的改动时一次读,
    /// 有时在同一个读版本里一并读出改动涉及的 id 所在的源。`pending` 是读之前取的那份覆盖层快照,
    /// 调用方接着套「路上的可播放歌」「总数为零」两条规则时要用它,不能另取一份。
    func songCountsWithPlayable() throws -> (
        totals: [String: Int], playable: [String: Int], excluded: [String: Int], pending: [String: LibrarySongOverlay.Lookup]
    ) {
        let (pending, ids) = try pendingOverlayIDs(treatingAsRemoved: [])
        guard !ids.isEmpty else {
            let fused = try catalog.songAndPlayableCountsBySource()
            return (fused.totals, fused.playableCounts, fused.excludedCounts, pending)
        }
        let (counts, catalogSource) = try catalog.readingOneVersion { version in
            try version.songAndPlayableCountsAndSources(forIDs: ids)
        }.value
        let totals = Self.counts(counts.totals, applying: pending, treatingAsRemoved: [], ids: ids, catalogSource: catalogSource)
        return (totals, counts.playableCounts, counts.excludedCounts, pending)
    }
}

extension MusicLibrary {
    /// 首次发布时只做一次按源聚合。读的途中如果目录切换或有写入，旧结果不能覆盖新一批的增量。
    func prepareLaunchCatalog(reconcilingExclusions: Bool = true) async -> (counted: Bool, exclusionCandidates: [Song]) {
        guard let host = catalogHost, host.revisions.isReadable else { return (false, []) }
        for _ in 0..<2 {
            guard isPreparing, let token = serverSyncReadToken(), let lookup = host.songLookup() else { return (false, []) }
            let revision = host.revisions.songs
            let serial = sourceCountLedger.batchSerial
            do {
                let retained = deviceLocalExcludedSongsByID
                let identities = reconcilingExclusions ? deviceLocalExcludedSongIdentities : []
                let (classification, counts, candidates) = try await host.reader.read { catalog in
                    let counts = try catalog.songAndPlayableCountsBySource()
                    let classification = try? Self.readCatalogClassification(catalog)
                    let candidates = Result { try lookup.localExclusionCandidates(
                        retainedSongs: retained, identities: identities, sourceIDs: Array(counts.keys)
                    ) }
                    return (classification, counts, candidates)
                }
                guard isPreparing, catalogHost === host, host.revisions.songs == revision,
                      serverSyncReadToken() == token, sourceCountLedger.batchSerial == serial else { continue }
                let totals = counts.totals
                let playable = counts.playableCounts
                seedSourceCountLedger(totals: totals, playable: playable, excluded: counts.excludedCounts, publishing: false)
                songCountBySourceID = totals
                sourceIDsWithPlayableSongs = Set(playable.keys).subtracting(disabledSourceIDs)
                if let classification { applyCatalogClassification(classification) }
                if case .failure(let error) = candidates { noteCatalogByIDReadFailure(error) }
                return (classification != nil, (try? candidates.get()) ?? [])
            } catch {
                plog("Launch catalog counts unavailable: \(error)")
                return (false, [])
            }
        }
        return (false, [])
    }

    /// 刷新源的歌数时,「按源总数」要不要一并写进 `songCountBySourceID`,以及按哪一个读法取。
    enum SourceTotalsPublication {
        /// 只刷新「有可播放歌的源」。
        case none
        /// 总数也写:读法是权威目录读法或模型不在时的读法(入库批次之后)。
        case lookup
        /// 总数也写:只在模型不在内存里的读法可用时(目录变化的同步路径)。
        case lookupOutsideTheModel
    }

    #if DEBUG
    /// 测试:刷新源的歌数时读目录做的整表聚合次数(融合之前每次刷新最多三次,融合之后一次)。
    static var sourceCountScansForTesting = 0
    #endif

    private func noteSourceCountScan() {
        #if DEBUG
        Self.sourceCountScansForTesting += 1
        #endif
    }

    /// 只刷新 `sourceIDsWithPlayableSongs`(等待中的写、停用源按目录当下的样子算)。
    func refreshSourceIDsWithPlayableSongs() {
        refreshSourceCounts(publishing: .none)
    }

    /// 一次聚合读出每个源的总数与可播放数,写 `songCountBySourceID`(按 `totals`)与 `sourceIDsWithPlayableSongs`。
    ///
    /// 数与分三次读(总数、可播放数、有等待中的写时再读一遍总数)时相同:总数仍按路上的改动算,可播放数仍来自目录,
    /// 等待中的可播放歌让它的源算有、总数为零的源不算有。融合读不了时(读法不在、目录不可读)退回逐项读,各项失败的处理同以前。
    ///
    /// 目录读不出可播放数时 `sourceIDsWithPlayableSongs` 保持上一次的值:「读不出」不是「没有」,
    /// 空集合会让源卡片藏起「全部下载」(`SourceCachePlayableSources.hasPlayableSongs`)、让智能歌单的候选
    /// 不再避开已有的路径(`AIPlaylistEditorView`)。
    func refreshSourceCounts(publishing totalsMode: SourceTotalsPublication) {
        let lookup = authoritativeCatalogLookup ?? lookupOutsideTheModel
        let totalsLookup: LibraryCatalogSongLookup?
        switch totalsMode {
        case .none: totalsLookup = nil
        case .lookup: totalsLookup = lookup
        case .lookupOutsideTheModel: totalsLookup = lookupOutsideTheModel
        }
        let readable = catalogHost?.mirror.readableCatalog
        var totals: [String: Int]?
        var playable: [String: Int]?
        var excluded: [String: Int] = [:]
        var overlayAtRead: [String: LibrarySongOverlay.Lookup]?
        if readable != nil, let lookup {
            noteSourceCountScan()
            if let both = try? lookup.songCountsWithPlayable() {
                totals = both.totals
                playable = both.playable
                excluded = both.excluded
                overlayAtRead = both.pending
            }
        }
        if playable == nil, let readable {
            noteSourceCountScan()
            playable = try? readable.songCountsBySource(LibrarySongScope(includesDisabledSources: false, playableOnly: true))
        }
        if totals == nil, let totalsLookup {
            noteSourceCountScan()
            totals = try? totalsLookup.songCountsBySource()
        }
        if totalsLookup != nil, let totals { songCountBySourceID = totals }
        // 路上没有未落盘的改动时这一次读到的就是权威值:给每源歌数账本播种(之后入库的一批按增量走,不再整表读)。
        if let totals, let playable, overlayAtRead?.isEmpty == true {
            seedSourceCountLedger(totals: totals, playable: playable, excluded: excluded, publishing: false)
        }

        guard var counts = playable else { return }
        if let lookup {
            // 融合读成了就用它读之前取的那份覆盖层:镜像恰好在读与这里之间把删除落了盘、清掉覆盖层时,
            // 另取一份会是空的,刚删光的源就会带着读到的旧可播放数留在「有可播放歌」里,要等下一次目录变化才纠正。
            let pending = overlayAtRead ?? lookup.pendingWrites.pendingLookups()
            if !pending.isEmpty {
                let visibility = songVisibility
                for state in pending.values {
                    if case .present(let song) = state,
                       song.isPlayable,
                       visibility.shows(song),
                       admittedOutsideTheModel(song) != nil {
                        counts[song.sourceID, default: 0] = max(1, counts[song.sourceID, default: 0])
                    }
                }
                if totals == nil { noteSourceCountScan() }
                if let totalBySource = totals ?? (try? lookup.songCountsBySource()) {
                    for (sourceID, total) in totalBySource where total <= 0 {
                        counts.removeValue(forKey: sourceID)
                    }
                }
            }
        }
        let next = Set(counts.compactMap { $0.value > 0 ? $0.key : nil })
        if next != sourceIDsWithPlayableSongs {
            sourceIDsWithPlayableSongs = next
        }
    }
}
