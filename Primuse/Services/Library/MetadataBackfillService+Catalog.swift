import Foundation
import os
import PrimuseKit

extension MetadataBackfillService {
    /// 目录流式遍历快照:叠上还在路上的按 id 写入(含改名与新增)以及本机移除排除项,在主线程或后台执行器上均可安全遍历。
    struct CatalogSongStreamSnapshot: Sendable {
        let catalog: LibraryCatalog
        let pending: [String: LibrarySongOverlay.Lookup]
        let admits: @Sendable (Song) -> Bool

        func forEachSong(
            scope: LibrarySongScope = .everything,
            _ visit: (Song) -> Bool
        ) throws {
            let job = HeavyJobLedger.begin("backfill.walk")
            defer { HeavyJobLedger.end(job) }
            let renamedTargetByOldID = Self.renamedTargets(from: pending)
            let scopedSourceID = Self.singleSourceID(of: scope)
            var seenPending = Set<String>()
            var stopped = false
            try catalog.forEachSong(scope) { _, song in
                let current: Song
                switch pending[song.id] {
                case .deleted?:
                    seenPending.insert(song.id)
                    guard let newID = renamedTargetByOldID[song.id] else { return true }
                    seenPending.insert(newID)
                    var moved = song
                    moved.id = newID
                    current = moved
                case .present(let updated)?:
                    seenPending.insert(song.id)
                    current = updated
                case .renamed?:
                    seenPending.insert(song.id)
                    current = song
                case .unknown?, nil:
                    current = song
                }
                if let scopedSourceID, current.sourceID != scopedSourceID { return true }
                guard admits(current) else { return true }
                let keepGoing = visit(current)
                if !keepGoing { stopped = true }
                return keepGoing
            }
            guard !stopped, !pending.isEmpty else { return }
            for id in pending.keys.sorted() where !seenPending.contains(id) {
                guard case .present(let added)? = pending[id] else { continue }
                if let scopedSourceID, added.sourceID != scopedSourceID { continue }
                guard admits(added) else { continue }
                if !visit(added) { return }
            }
        }

        func forEachSongWithMaintenance(
            scope: LibrarySongScope = .everything,
            store: MetadataBackfillMaintenanceStore,
            _ visit: (Song, LibraryCatalogMaintenanceRow) -> Bool
        ) throws {
            let job = HeavyJobLedger.begin("backfill.walk")
            defer { HeavyJobLedger.end(job) }
            // 登记这一趟:遍历中途落库的改动给早读的行重放,记账迁进目录换存法也等它走完(见 `MetadataBackfillMaintenanceStore.Walk`)。
            let walk = store.beginWalk()
            defer { store.endWalk(walk) }
            let renamedTargetByOldID = Self.renamedTargets(from: pending)
            let scopedSourceID = Self.singleSourceID(of: scope)
            var seenPending = Set<String>()
            var stopped = false
            try catalog.forEachSongMaintenance(scope) { _, song, row in
                let current: Song
                switch pending[song.id] {
                case .deleted?:
                    seenPending.insert(song.id)
                    guard let newID = renamedTargetByOldID[song.id] else { return true }
                    seenPending.insert(newID)
                    var moved = song
                    moved.id = newID
                    current = moved
                case .present(let updated)?:
                    seenPending.insert(song.id)
                    current = updated
                case .renamed?:
                    seenPending.insert(song.id)
                    current = song
                case .unknown?, nil:
                    current = song
                }
                if let scopedSourceID, current.sourceID != scopedSourceID { return true }
                guard admits(current) else { return true }
                let keepGoing = visit(current, store.overlaid(row, for: current.id, in: walk))
                if !keepGoing { stopped = true }
                return keepGoing
            }
            guard !stopped, !pending.isEmpty else { return }
            for id in pending.keys.sorted() where !seenPending.contains(id) {
                guard case .present(let added)? = pending[id] else { continue }
                if let scopedSourceID, added.sourceID != scopedSourceID { continue }
                guard admits(added) else { continue }
                if !visit(added, store.row(id)) { return }
            }
        }

        func matchingSongIDs(
            scope: LibrarySongScope = .everything,
            among candidates: Set<String>? = nil,
            where predicate: (Song) -> Bool
        ) -> Set<String> {
            if let candidates, candidates.isEmpty { return [] }
            var matched = Set<String>()
            try? forEachSong(scope: scope) { song in
                if let candidates, !candidates.contains(song.id) { return true }
                if predicate(song) { matched.insert(song.id) }
                return true
            }
            return matched
        }

        static func renamedTargets(from pending: [String: LibrarySongOverlay.Lookup]) -> [String: String] {
            guard !pending.isEmpty else { return [:] }
            var targets: [String: String] = [:]
            for (newID, state) in pending {
                if case .renamed(let oldID) = state {
                    targets[oldID] = newID
                }
            }
            return targets
        }

        private static func singleSourceID(of scope: LibrarySongScope) -> String? {
            guard let sourceID = scope.sourceID, scope.kinds == nil, scope.includesDisabledSources else { return nil }
            return sourceID
        }
    }

    #if DEBUG
    /// 测试:设成空数组之后每走一遍「不许驱逐的封面」记一笔(哪个目录、是不是在主线程上);nil 时不记。
    nonisolated static let evictionProtectionWalksOnMainForTesting = OSAllocatedUnfairLock<[(catalog: String, onMain: Bool)]?>(
        initialState: nil
    )
    #endif

    /// 「不许为了腾空间删掉」的封面(见 `evictionProtectedCoverRefs()`):整库走一遍,哪个线程都行。nil:走的时候目录答不了。
    nonisolated static func evictionProtectedCoverRefs(in stream: CatalogSongStreamSnapshot, directIDs: Set<String>) -> Set<String>? {
        #if DEBUG
        let isMain = Thread.isMainThread, catalog = stream.catalog.path
        evictionProtectionWalksOnMainForTesting.withLock { $0?.append((catalog, isMain)) }
        #endif
        var refs: Set<String> = []
        do {
            try stream.forEachSong { song in
                guard directIDs.contains(song.sourceID) || song.isCueTrack || song.isStreamDescriptor,
                      let ref = song.coverArtFileName, !ref.isEmpty,
                      !ref.contains("/"), !ref.contains("://") else { return true }
                refs.insert(ref)
                return true
            }
            return refs
        } catch {
            return nil
        }
    }

    /// 同上,在全局队列上走(DL9):定期清理在退到后台十几秒后到这里,以前在主线程上走,37 万首的真机上主线程被它卡了
    /// 8 秒以上(还排在目录读连接池后面等)。`stream` 为 nil(曲库答不出来)时为 nil。
    nonisolated static func evictionProtectedCoverRefsOffTheMain(
        _ stream: CatalogSongStreamSnapshot?, directIDs: Set<String>
    ) async -> Set<String>? {
        guard let stream else { return nil }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: evictionProtectedCoverRefs(in: stream, directIDs: directIDs))
            }
        }
    }

    func makeCatalogSongStream(extraSourceIDs: Set<String> = []) -> CatalogSongStreamSnapshot? {
        guard library.isUsable,
              let host = library.catalogHost,
              host.revisions.isReadable,
              host.pendingWrites.answersLikeMemory,
              let catalog = host.mirror.readableCatalog else { return nil }
        let pending = host.pendingWrites.pendingLookups()
        let exclusions = library.deviceLocalExcludedSongIdentities
        let knownSources = backfillableSourceIDs()
            .union(manuallyReadableSourceIDs())
            .union(extraSourceIDs)
            .union(pending.values.compactMap { state -> String? in
                guard case .present(let song) = state else { return nil }
                return song.sourceID
            })
        let prefixes: [String: String] = exclusions.isEmpty ? [:] : Dictionary(
            knownSources.compactMap { id in library.sourceIdentityResolver?(id).map { (id, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        return CatalogSongStreamSnapshot(catalog: catalog, pending: pending) { song in
            exclusions.isEmpty || LibrarySongAdmissionPolicy.verdict(
                for: song, prefix: prefixes[song.sourceID], tombstones: [], deviceExclusions: exclusions
            ) != .blockedByDeviceExclusion
        }
    }

    /// 启动时推迟的那批行:已经核过标题、只差封面的。遍历出错或被取消时为 nil,不拿半截当整份。遍历中途落库的改动、
    /// 记账迁进目录换存法都由 `MetadataBackfillMaintenanceStore.Walk` 兜住(以前偶发 500 行只认出 389 行)。
    nonisolated static func artworkOnlyCandidates(
        _ stream: CatalogSongStreamSnapshot, store: MetadataBackfillMaintenanceStore, readable: Set<String>,
        peerCovers: [String: String], _ workReasons: (Song, LibraryCatalogMaintenanceRow) -> MetadataBackfillWorkReasons
    ) -> Set<String>? {
        var ids = Set<String>()
        do {
            try stream.forEachSongWithMaintenance(store: store) { song, row in
                guard readable.contains(song.sourceID), !song.isCueTrack, !song.isStreamDescriptor,
                      peerCovers[song.id] == nil else { return true }
                if row.flags.contains(.titleChecked), workReasons(song, row) == .artwork { ids.insert(song.id) }
                return !Task.isCancelled
            }
        } catch {
            return nil
        }
        return Task.isCancelled ? nil : ids
    }

    /// 流式查找并按批替换需要迁移修正的行,返回被替换行的 ID 集合。
    @discardableResult
    func replaceMatchingSongsInCatalog(
        using stream: CatalogSongStreamSnapshot,
        batchSize: Int = 500,
        transform: (Song) -> Song?
    ) -> Set<String> {
        var changedIDs = Set<String>()
        var matched: [Song] = []
        // 遍历读到的可能是冻结快照(大曲库重建分组期间)或早先的行:按 id 重读此刻存着的那一行(实时目录加在途写入)再改再写,
        // 不拿旧行整行盖掉这期间落库的标签、歌词、封面,也不把这期间删掉的歌写回来;这一批读不出来就不写。
        func replaceMatched() {
            var current = matched
            if let lookup = library.lookupOutsideTheModel {
                let rows = library.rowsForWritingWithoutTheModel(matched.map(\.id), lookup: lookup) ?? [:]
                current = matched.compactMap { rows[$0.id] }
            }
            let updated = current.compactMap(transform)
            if !updated.isEmpty { library.replaceSongs(updated) }
            changedIDs.formUnion(updated.map(\.id))
            matched.removeAll(keepingCapacity: true)
        }
        try? stream.forEachSong { song in
            guard transform(song) != nil else { return true }
            matched.append(song)
            if matched.count >= batchSize { replaceMatched() }
            return true
        }
        if !matched.isEmpty { replaceMatched() }
        return changedIDs
    }

    /// 单源在目录与在途写入中的歌曲 ID 集合(含停用源)。
    func catalogSongIDsSync(forSource sourceID: String) -> Set<String> {
        guard let host = library.catalogHost,
              host.revisions.isReadable,
              let catalog = host.mirror.readableCatalog else { return [] }
        var ids = (try? catalog.songIDSet(.source(sourceID))) ?? []
        let pending = host.pendingWrites.pendingLookups()
        if !pending.isEmpty {
            let renamed = CatalogSongStreamSnapshot.renamedTargets(from: pending)
            for (id, state) in pending {
                switch state {
                case .deleted:
                    if ids.remove(id) != nil, let newID = renamed[id] {
                        ids.insert(newID)
                    }
                case .present(let song):
                    if song.sourceID == sourceID {
                        ids.insert(id)
                    } else {
                        ids.remove(id)
                    }
                case .renamed, .unknown:
                    break
                }
            }
        }
        return ids
    }

    /// 多个源(含停用的)在曲库目录与在途写入里的歌曲 ID,主线程外读一列;目录读不了时 nil。
    static func catalogSongIDs(ofSources sourceIDs: Set<String>, library: MusicLibrary) async -> Set<String>? {
        guard let host = library.catalogHost, host.revisions.isReadable else { return nil }
        let pending = host.pendingWrites.pendingLookups()
        do {
            var ids = try await host.reader.read { catalog in
                try sourceIDs.reduce(into: Set<String>()) { result, sourceID in
                    result.formUnion(try catalog.songIDSet(.source(sourceID)))
                }
            }
            if !pending.isEmpty {
                let renamed = CatalogSongStreamSnapshot.renamedTargets(from: pending)
                for (id, state) in pending {
                    switch state {
                    case .deleted:
                        if ids.remove(id) != nil, let newID = renamed[id] {
                            ids.insert(newID)
                        }
                    case .present(let song):
                        if sourceIDs.contains(song.sourceID) {
                            ids.insert(id)
                        } else {
                            ids.remove(id)
                        }
                    case .renamed, .unknown:
                        break
                    }
                }
            }
            return ids
        } catch {
            plog("📥 Backfill: removed-source ids could not be read from the catalog (\(error))")
            return nil
        }
    }
}
