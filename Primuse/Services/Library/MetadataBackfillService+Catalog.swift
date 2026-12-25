import Foundation
import os
import PrimuseKit

extension MetadataBackfillService {
    /// 目录流式遍历快照:叠上还在路上的按 id 写入(含改名与新增)以及本机移除排除项,在主线程或后台执行器上均可安全遍历。
    struct CatalogSongStreamSnapshot: Sendable {
        let catalog: LibraryCatalog
        let pending: [String: LibrarySongOverlay.Lookup]
        /// 跳过标成「不放进资料库」的文件夹。目录里的按类别去掉,不逐行拿路径去比标签;还没写进目录的那几首照 `hiddenFolders` 问。
        var skipsExcluded = false
        var hiddenFolders: SpokenWordFolderRules?
        let admits: @Sendable (Song) -> Bool

        /// 改过、还没写进目录的那几首此刻的样子。
        var pendingSongs: [Song] {
            pending.values.compactMap { state in
                if case .present(let song) = state { song } else { nil }
            }
        }

        func forEachSong(
            scope: LibrarySongScope = .everything,
            _ visit: (Song) -> Bool
        ) throws {
            #if DEBUG
            let isMain = Thread.isMainThread, path = catalog.path
            MetadataBackfillService.songWalksOnMainForTesting.withLock { $0?.append((path, isMain)) }
            #endif
            let job = HeavyJobLedger.begin("backfill.walk")
            defer { HeavyJobLedger.end(job) }
            let renamedTargetByOldID = Self.renamedTargets(from: pending)
            let scopedSourceID = Self.singleSourceID(of: scope)
            var seenPending = Set<String>()
            var stopped = false
            try catalog.forEachSong(listed(scope)) { _, song in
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
                    guard hiddenFolders?.excludes(updated) != true else { return true }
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
                guard case .present(let added)? = pending[id], hiddenFolders?.excludes(added) != true else { continue }
                if let scopedSourceID, added.sourceID != scopedSourceID { continue }
                guard admits(added) else { continue }
                if !visit(added) { return }
            }
        }

        func forEachSongWithMaintenance(
            scope: LibrarySongScope = .everything,
            store: MetadataBackfillMaintenanceStore,
            plan: LibraryInspectionPlan? = nil,
            _ visit: (Song, LibraryCatalogMaintenanceRow) -> Bool
        ) throws {
            var start: Int32 = 0
            try forEachSongWithMaintenance(after: &start, scope: scope, store: store, plan: plan, visit)
        }

        /// 从 `rowid` 之后走起,走到哪儿就把它推到哪儿:停下之后拿它接着走,已经看过的不再看(还没写进目录的那几首每次都再看)。
        /// `plan`:只要还有事的那几首时给它,就不把整段都读一遍。
        func forEachSongWithMaintenance(
            after rowid: inout Int32,
            scope: LibrarySongScope = .everything,
            store: MetadataBackfillMaintenanceStore,
            plan: LibraryInspectionPlan? = nil,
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
            try catalog.forEachSongMaintenance(listed(scope), afterRowid: rowid, plan: plan) { reached, song, row in
                defer { rowid = reached }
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
                    guard hiddenFolders?.excludes(updated) != true else { return true }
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
                guard case .present(let added)? = pending[id], hiddenFolders?.excludes(added) != true else { continue }
                if let scopedSourceID, added.sourceID != scopedSourceID { continue }
                guard admits(added) else { continue }
                if !visit(added, store.row(id)) { return }
            }
        }

        /// 整库走一遍,按库内顺序给出符合的 id。nil:走的时候目录答不了,不拿半截当整份。
        func matchingSongIDs(among candidates: Set<String>? = nil, where predicate: (Song) -> Bool) -> [String]? {
            var matched: [String] = []
            do {
                try forEachSong { song in
                    if let candidates, !candidates.contains(song.id) { return true }
                    if predicate(song) { matched.append(song.id) }
                    return true
                }
            } catch {
                return nil
            }
            return matched
        }

        /// 同上,在全局队列上走:要解码每一首歌,二十万首在主线程上一趟就是好几秒。
        func matchingSongIDsOffTheMain(
            among candidates: Set<String>? = nil, where predicate: @escaping @Sendable (Song) -> Bool
        ) async -> [String]? {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: matchingSongIDs(among: candidates, where: predicate))
                }
            }
        }

        /// 库里一首歌都没有(新装):没有什么可走的。读不出来时按有歌算。
        var hasNoSongs: Bool { pending.isEmpty && (try? catalog.containsSongs(.everything)) == false }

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

        private func listed(_ scope: LibrarySongScope) throws -> LibrarySongScope {
            guard skipsExcluded, scope == .everything || Self.singleSourceID(of: scope) != nil else { return scope }
            return try catalog.everythingListed(sourceID: scope.sourceID)
        }

        private static func singleSourceID(of scope: LibrarySongScope) -> String? {
            guard let sourceID = scope.sourceID, scope.kinds == nil, scope.includesDisabledSources else { return nil }
            return sourceID
        }
    }

    #if DEBUG
    /// 测试:设成空数组之后每次整首整首地走曲库(`CatalogSongStreamSnapshot.forEachSong`)记一笔(哪个目录、是不是在主线程上);nil 时不记。
    nonisolated static let songWalksOnMainForTesting = OSAllocatedUnfairLock<[(catalog: String, onMain: Bool)]?>(initialState: nil)

    /// 测试:设成空数组之后每走一遍「不许驱逐的封面」记一笔(哪个目录、是不是在主线程上);nil 时不记。
    nonisolated static let evictionProtectionWalksOnMainForTesting = OSAllocatedUnfairLock<[(catalog: String, onMain: Bool)]?>(
        initialState: nil
    )
    #endif

    /// 「不许为了腾空间删掉」的封面(见 `evictionProtectedCoverRefs()`):整库看一遍封面那一列,哪个线程都行。nil:此刻目录答不了。
    /// 还没写进目录的几首另算;它们在目录里的旧封面也一并留着,多留一轮无妨。
    nonisolated static func evictionProtectedCoverRefs(in stream: CatalogSongStreamSnapshot, directIDs: Set<String>) -> Set<String>? {
        #if DEBUG
        let isMain = Thread.isMainThread, catalog = stream.catalog.path
        evictionProtectionWalksOnMainForTesting.withLock { $0?.append((catalog, isMain)) }
        #endif
        guard var refs = try? stream.catalog.localCoverReferences(ofSources: directIDs) else { return nil }
        for song in stream.pendingSongs where directIDs.contains(song.sourceID) || song.isCueTrack || song.isStreamDescriptor {
            if let ref = song.coverArtFileName, !ref.isEmpty, !ref.contains("/") { refs.insert(ref) }
        }
        return refs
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

    /// 歌里指着封面库自己的文件、本机却读不到的那些封面。查文件要在主线程外。用户自己挑的不算:摘掉之后会换成
    /// 文件里的那张;要显示它时再单独去找(见 `recoverMissingCover`)。
    nonisolated static func unreadableCoverRefs(in stream: CatalogSongStreamSnapshot, store: MetadataAssetStore) -> Set<String> {
        let references = (try? stream.catalog.localCoverReferences()) ?? []
        return references.union(stream.pendingSongs.compactMap(\.coverArtFileName)).filter {
            MetadataAssetStore.isLocalCoverFileName($0) && StoredArtworkOrigin.resolve($0) != .selected
                && !store.hasReadableCoverFile(named: $0) && !store.isCoverContentEvicted(named: $0)
        }
    }

    /// 定期清理里封面库的那一步,做完就记下:后面的步骤没来得及做,下一次接着做后面的,不从头再来。
    func performDueArtworkMaintenance(every interval: TimeInterval, now: Date = Date()) async -> Bool {
        let store = LibraryMaintenanceDefaults.store, key = "primuse.fileMaintenance.artworkCompleted.v1"
        guard AutomaticMaintenanceCadencePolicy.isDue(
            lastCompletedAt: store.object(forKey: key) as? Date, now: now, minimumInterval: interval
        ) else { return true }
        guard await performScheduledArtworkMaintenance() else { return false }
        store.set(now, forKey: key)
        return true
    }

    /// `skipsExcluded`:挑要读的歌时跳过标成「不放进资料库」的文件夹。默认不跳:一次性修复、清掉读不到的封面这类改行的活
    /// 只做一遍,跳过的歌放回资料库之后就再也修不到了。
    func makeCatalogSongStream(extraSourceIDs: Set<String> = [], skipsExcluded: Bool = false) -> CatalogSongStreamSnapshot? {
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
        return CatalogSongStreamSnapshot(
            catalog: catalog, pending: pending, skipsExcluded: skipsExcluded,
            hiddenFolders: skipsExcluded ? library.shownExclusions : nil
        ) { song in
            exclusions.isEmpty || LibrarySongAdmissionPolicy.verdict(
                for: song, prefix: prefixes[song.sourceID], tombstones: [], deviceExclusions: exclusions
            ) != .blockedByDeviceExclusion
        }
    }

    /// 挑「已经核过标题、只差封面」的行时照哪一刻的曲库与设置。
    struct ArtworkFilterInput: Sendable {
        let stream: CatalogSongStreamSnapshot
        let store: MetadataBackfillMaintenanceStore
        let readable: Set<String>
        let peerCovers: [String: String]
        let workReasons: @Sendable (Song, LibraryCatalogMaintenanceRow) -> MetadataBackfillWorkReasons
        /// 只差封面的也算还有事:有账时只看那几行。
        var rows: UnfinishedRows? = nil
        var plan: LibraryInspectionPlan? = nil
    }

    nonisolated static let artworkFilterPass = "backfill.filter"

    /// 启动时推迟的那批行:已经核过标题、只差封面的。取消了、或者目录几次都答不了时为 nil,不拿半截当整份。
    ///
    /// 每次打开都把整库走一遍(八十五万首约二十秒的处理器时间),经整库任务的门:没人在等它,界面等着的先走,机器热着时
    /// 不走;走着时来了更急的就停下让位,之后接着往后走。补读要等它的时候会来催(`waitForArtworkFilter`)。
    static func artworkOnlyCandidates(
        through gate: LibraryPassGate, input: @MainActor () -> ArtworkFilterInput?
    ) async -> Set<String>? {
        var candidates = Set<String>()
        var rowid: Int32 = 0
        // 目录答不了、遍历出错就从停下的地方再走。
        for _ in 0..<3 {
            var failed = false
            while !failed {
                guard let ticket = await gate.admit(.passive, as: artworkFilterPass) else { return nil }
                guard let current = input() else { break }
                let scan = Task.detached(priority: .utility) { [rowid] in
                    var filter = current
                    filter.plan = current.rows?.plan()
                    return Self.artworkOnlyRows(filter, after: rowid) { ticket.shouldYield }
                }
                let found = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
                guard !Task.isCancelled else { return nil }
                guard let found else {
                    failed = true
                    continue
                }
                candidates.formUnion(found.ids)
                guard let stoppedAt = found.stoppedAt else { return candidates }
                rowid = stoppedAt
                ticket.pause()
            }
        }
        return nil
    }

    /// 从 `rowid` 之后走起;`stoppedAt` 是让位时停在哪儿,nil 是走完了。遍历出错或被取消时为 nil。遍历中途落库的改动、
    /// 记账迁进目录换存法都由 `MetadataBackfillMaintenanceStore.Walk` 兜住(以前偶发 500 行只认出 389 行)。
    nonisolated static func artworkOnlyRows(
        _ input: ArtworkFilterInput, after rowid: Int32, shouldYield: () -> Bool
    ) -> (ids: Set<String>, stoppedAt: Int32?)? {
        var ids = Set<String>()
        var reached = rowid
        var (visited, yields) = (0, false)
        do {
            try input.stream.forEachSongWithMaintenance(after: &reached, store: input.store, plan: input.plan) { song, row in
                if input.readable.contains(song.sourceID), !song.isCueTrack, !song.isStreamDescriptor,
                   input.peerCovers[song.id] == nil, row.flags.contains(.titleChecked),
                   input.workReasons(song, row) == .artwork {
                    ids.insert(song.id)
                }
                visited += 1
                if visited % 1_024 == 0, shouldYield() { yields = true }
                return !yields && !Task.isCancelled
            }
        } catch {
            return nil
        }
        return Task.isCancelled ? nil : (ids, yields ? reached : nil)
    }

    /// 补读开工前等它挑完,不为只差封面的行去读文件。平常的补读先让界面等着的那几趟走,最多等半分钟;用户点的、刚扫描完的、
    /// 在后台的(时间有限)不等,让它马上走。补读被叫停时不再等。
    func waitForArtworkFilter() async {
        guard let filter = inspectedArtworkDeferralTask else { return }
        let hurry = Task { [weak self, passGate] in
            for _ in 0..<30 where self?.executionMode == .standard {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            if !Task.isCancelled { passGate.expedite(Self.artworkFilterPass) }
        }
        let (finished, continuation) = AsyncStream<Void>.makeStream()
        let relay = Task {
            await filter.value
            continuation.finish()
        }
        for await _ in finished {}
        hurry.cancel()
        relay.cancel()
    }

    /// 流式查找并按批替换需要迁移修正的行。整库那一趟在主线程外,只记下 id;之后每 `batchSize` 首在主线程上重读、改、写,
    /// 两批之间让出主线程。交给目录、还没写进去的至多 `LibraryScale.importBatchSize` 首:到了就等最早那一批写进去再交下一批
    /// (以前只管往队列里放,二十万首的库清一次封面,队列里攒过十三万首整行)。
    /// `complete` 为 false:那一趟没走完,有一批读不出来,目录不再写了,或者调用方取消了(没写的行原样留着,再走一次还认得出来)。
    @discardableResult
    func replaceMatchingSongsInCatalog(
        using stream: CatalogSongStreamSnapshot,
        batchSize: Int = 500,
        transform: @escaping @Sendable (Song) -> Song?
    ) async -> (ids: Set<String>, complete: Bool) {
        guard let matched = await stream.matchingSongIDsOffTheMain(where: { transform($0) != nil }) else { return ([], false) }
        var changedIDs = Set<String>()
        var complete = true
        var queued = CatalogWritesOnTheWay(limit: LibraryScale.importBatchSize)
        for start in stride(from: 0, to: matched.count, by: batchSize) {
            if start > 0 { await Task.yield() }
            let ids = Array(matched[start..<min(matched.count, start + batchSize)])
            guard await queued.waitForRoom(for: ids.count), !Task.isCancelled else {
                complete = false
                break
            }
            await readRowsAheadOffTheMain(ids)
            // 正在删一个源时整行改写会连同整行排进内存等它删完:等它删完再交。
            await library.waitForSourceRemoval()
            // 遍历读到的可能是冻结快照(大曲库重建分组期间)或早先的行:按 id 重读此刻存着的那一行(实时目录加在途写入)再改再写,
            // 不拿旧行整行盖掉这期间落库的标签、歌词、封面,也不把这期间删掉的歌写回来;这一批读不出来就不写。
            guard let lookup = library.lookupOutsideTheModel,
                  let rows = library.rowsForWritingWithoutTheModel(ids, lookup: lookup) else {
                complete = false
                continue
            }
            let updated = ids.compactMap { rows[$0] }.compactMap(transform)
            if !updated.isEmpty {
                library.replaceSongs(updated)
                queued.handedOver(updated.count, to: library.catalogHost)
            }
            changedIDs.formUnion(updated.map(\.id))
        }
        // 最后几批也写进去了才算做完:一次性修复据此记「做过了」。
        if complete { complete = await queued.waitForAll() }
        return (changedIDs, complete)
    }

    /// 这一趟交给目录、还没确认写进去的那几批。
    @MainActor
    struct CatalogWritesOnTheWay {
        let limit: Int
        private var batches: [(host: LibraryCatalogHost, sequence: UInt64, rows: Int)] = []

        init(limit: Int) { self.limit = limit }

        /// `replaceSongs` 刚交了 `rows` 首:登记与它在主线程的同一拍里做,此刻最后一个序号不早于这一批。
        mutating func handedOver(_ rows: Int, to host: LibraryCatalogHost?) {
            guard let host else { return }
            batches.append((host, host.pendingWrites.lastSequence, rows))
        }

        /// 等到再交 `rows` 首也不超过上限。false:等不到了(见 `LibraryCatalogHost.waitUntilWritten`)。
        mutating func waitForRoom(for rows: Int) async -> Bool {
            while let oldest = batches.first, batches.reduce(rows, { $0 + $1.rows }) > limit {
                #if DEBUG
                MetadataBackfillService.catalogWriteWaitsForTesting?(oldest.host.pendingWrites.pendingCount)
                #endif
                guard await oldest.host.waitUntilWritten(through: oldest.sequence) else { return false }
                batches.removeFirst()
            }
            return true
        }

        func waitForAll() async -> Bool {
            guard let last = batches.last else { return true }
            return await last.host.waitUntilWritten(through: last.sequence)
        }
    }

    /// 先在主线程外把这一批读进行缓存,主线程上按 id 的那几遍就不用再查目录、解码。只为省主线程的时间:读不到、
    /// 或者读的时候目录又写过而没留下,主线程上照旧自己读。
    func readRowsAheadOffTheMain(_ ids: [String]) async {
        guard let lookup = library.lookupOutsideTheModel else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                _ = try? lookup.songs(ids: ids)
                continuation.resume()
            }
        }
    }

    #if DEBUG
    /// 测试:交出去的行到了上限、要等目录写进去时调一次,带上此刻还没写进去的行数。
    static var catalogWriteWaitsForTesting: ((Int) -> Void)?
    #endif

    // MARK: One-time repairs

    /// 一次性修复(`runOneTimeRepairsAfterLibraryReady`)里整库走的那几趟。以前全在库就绪的那一拍、主线程上一趟接一趟:
    /// 从很旧的版本升上来(或者偏好丢了、曲库还在)时首屏要等它们全部走完。现在每一趟在主线程外走,走完接着往下做。
    struct OneTimeRepairWalks {
        /// 正在走的那一趟。它结束之前已经接着做了后面的修复,所以要么换成了下一趟,要么为 nil(都做完了)。
        var walk: Task<Void, Never>?
        /// 刚走完、还没用掉的结果。
        var finished: (key: String, ids: Set<String>)?
        /// 走着的时候有人要开工(`start()`):做完再开,不拿还没修好的账选批。
        var startRequested = false
    }

    /// 修复 `key` 要找的那些歌。nil:还在走(走完会从头再进 `runOneTimeRepairsAfterLibraryReady`),调用方就此返回、不记完成。
    func oneTimeRepairMatches(
        _ key: String, in stream: CatalogSongStreamSnapshot, among candidates: Set<String>? = nil,
        _ predicate: @escaping @Sendable (Song) -> Bool
    ) -> Set<String>? {
        oneTimeRepairResult(key, nothingToWalk: candidates?.isEmpty == true || stream.hasNoSongs) { _ in
            await stream.matchingSongIDsOffTheMain(among: candidates, where: predicate).map(Set.init)
        }
    }

    /// 同上,找到的行改好写回。
    func oneTimeRepairRewrites(
        _ key: String, in stream: CatalogSongStreamSnapshot, _ transform: @escaping @Sendable (Song) -> Song?
    ) -> Set<String>? {
        oneTimeRepairResult(key, nothingToWalk: stream.hasNoSongs) { service in
            let result = await service.replaceMatchingSongsInCatalog(using: stream, transform: transform)
            return result.complete ? result.ids : nil
        }
    }

    private func oneTimeRepairResult(
        _ key: String, nothingToWalk: Bool, _ walk: @escaping @MainActor (MetadataBackfillService) async -> Set<String>?
    ) -> Set<String>? {
        if let finished = oneTimeRepairs.finished, finished.key == key {
            oneTimeRepairs.finished = nil
            return finished.ids
        }
        if nothingToWalk { return [] }
        guard oneTimeRepairs.walk == nil else { return nil }
        oneTimeRepairs.walk = Task { [weak self] in
            guard let self else { return }
            let ids = await walk(self)
            oneTimeRepairs.walk = nil
            if let ids {
                oneTimeRepairs.finished = (key, ids)
                runOneTimeRepairsAfterLibraryReady()
            } else {
                plog("📥 Backfill: a one-time repair could not read the whole library; it stays due for the next launch")
                deferInspectedArtworkOnlyRows()
            }
            guard oneTimeRepairs.walk == nil else { return }
            oneTimeRepairs.finished = nil
            // 账改过了:剩余数重数一遍;等着开工的现在开。
            refreshQueue(startImmediately: false)
            guard oneTimeRepairs.startRequested else { return }
            oneTimeRepairs.startRequested = false
            start()
        }
        return nil
    }

    /// `start()` 要不要等一次性修复:还在走就记下来,做完由它开工。
    func startWaitsForOneTimeRepairs() -> Bool {
        guard oneTimeRepairs.walk != nil else { return false }
        oneTimeRepairs.startRequested = true
        return true
    }

    /// `waitUntilIdle()`:开工还排在一次性修复后面时等到它们做完。`stop()` 作废那次开工,调用方取消也不再等。
    func waitForStartQueuedBehindOneTimeRepairs() async {
        while oneTimeRepairs.walk != nil, oneTimeRepairs.startRequested, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(MetadataBackfillDrainWaitPolicy.drainPollInterval))
        }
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
