import Foundation
import os
import PrimuseKit

/// 歌曲模型不在内存里时推荐引擎(相似歌曲、歌曲电台、每日推荐)用的特征表:在曲库目录的一个版本里按库内顺序建
/// (`LibraryCatalog.discoveryFeatureColumns`),与装着模型时按 `musicSongs` 建的是同一张表(同一个 `append`、
/// 同样的歌、同样的先后),只是不经过 `[Song]`,只读表要的那几列。
///
/// - 按目录与表键(`LibraryCatalogDiscoveryKey`)记住。表键只在表读的东西变了时才动(R2):扫描写进一批、改了
///   标题 / 艺人 / 风格 / 年份、找到了第一张封面、停用一个源是另一个版本,下次用时重建;补读歌词、补码率与回放增益、
///   服务器播放次数、扫描索引给的文件名不动它。
/// - 写成 Caches 下的只读映射文件再映射回来,常驻的只有干净页。文件头记着来源(目录文件、这次导入、折叠用的语言与
///   系统、App 版本)、表键、格式、长度与校验和(`DiscoveryFeatureTable.writePersisted`):放掉之后(退后台、内存告警)
///   与重新启动之后,对得上就映射回来,不再整库重建;对不上、被截短、写坏的一律不用,重建。写不了文件时退回进程里的一份。
/// - 在主线程外建;同一个目录同时只建一次,同时来的请求等同一次。被动的界面要建时先过整库任务的门(`LibraryPasses`)。
/// - 被动的界面(`Freshness.settled`)在目录正一批批写着时可以先用上一份(`DiscoveryTableFreshnessPolicy`),不一批建一次。
/// - `release()`(退后台、内存告警时 `MusicDiscoveryEngine.releaseFeatureIndex()` 调)放掉在手的那份(文件留着),在建的停下。
enum MusicDiscoveryCatalogTable {
    /// 问的人要多新的表。
    enum Freshness: Sendable {
        /// 此刻目录的表:用户点的(电台、「相似歌曲」、Siri、车机电台)。
        case current
        /// 被动的界面(首页「为你推荐」、主卡推荐、车机首页):目录还在一批批写、上一份又不旧时先用上一份。
        case settled
        /// 同 `.settled`,而且没有占位在等(界面上有上一份结果,或者是播放中的提示):机器热着、别的整库任务在跑时先用上一份,不为它抢着建。
        case unhurried
    }

    struct Key: Equatable, Sendable {
        let catalog: ObjectIdentifier
        let revision: Int64
    }

    private struct Entry {
        /// 弱引用:目录对象释放后同一个地址上的另一个目录不会认成这一份。
        weak var catalog: LibraryCatalog?
        let catalogID: ObjectIdentifier
        let key: LibraryCatalogDiscoveryKey
        let table: DiscoveryFeatureTable
        let installedAt: ContinuousClock.Instant

        func matches(_ catalog: LibraryCatalog, _ key: LibraryCatalogDiscoveryKey) -> Bool {
            self.catalog === catalog && self.key.matches(key)
        }
    }

    private struct Building {
        let catalog: ObjectIdentifier
        let generation: UInt64
        let task: Task<DiscoveryFeatureTable?, Never>
    }

    private struct State {
        var entry: Entry?
        var building: Building?
        /// 每次 `release()` 加一;建好时代数变了的不放进来。
        var generation: UInt64 = 0
        /// 测试与诊断:整库建过几次、从落盘的文件映射回来几次、被动的问法用了几次上一份;为 true 时一律答不了。
        var builds = 0
        var mapBacks = 0
        var previousAnswers = 0
        var refusesForTesting = false
        /// 测试用:「此刻」(看目录最近一次让表变了是不是还不到安静的时长)。
        var now: (@Sendable () -> Date)?
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())
    private static let passName = "discovery.table"

    private static let fileURL = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        .appendingPathComponent("Primuse", isDirectory: true)
        .appendingPathComponent("discovery-features-catalog.bin")

    static func release() {
        let task = state.withLock { state -> Task<DiscoveryFeatureTable?, Never>? in
            state.generation &+= 1
            state.entry = nil
            defer { state.building = nil }
            return state.building?.task
        }
        task?.cancel()
    }

    /// 测试与诊断:在手的那份的键、整库建过几次、映射回来几次、被动的问法用了几次上一份。
    static var snapshotForTesting: (key: Key?, builds: Int, mapBacks: Int, previousAnswers: Int) {
        state.withLock { state in
            (state.entry.map { Key(catalog: $0.catalogID, revision: $0.key.revision) }, state.builds, state.mapBacks,
             state.previousAnswers)
        }
    }

    /// 测试用:落盘的那份表的位置(弄坏、截短、换成别的文件)。
    static var fileURLForTesting: URL { fileURL }

    /// 测试用:此后一律答不了(`compute` 给 nil),直到改回 false。
    static func setRefusesForTesting(_ refuses: Bool) {
        state.withLock { $0.refusesForTesting = refuses }
    }

    static var isRefusingForTesting: Bool {
        state.withLock { $0.refusesForTesting }
    }

    /// 测试用:「此刻」换成 `now`(nil 恢复系统时钟)。
    static func setNowForTesting(_ now: (@Sendable () -> Date)?) {
        state.withLock { $0.now = now }
    }

    /// 在手的、与目录此刻的表键对得上的那一份;没有时 nil(不建、不映射)。读一条 meta 语句,给只能同步答的调用方。
    static func cachedTable(for catalog: LibraryCatalog) -> DiscoveryFeatureTable? {
        guard let key = try? catalog.discoveryTableKey(includingIdentity: false) else { return nil }
        return state.withLock { $0.entry?.matches(catalog, key) == true ? $0.entry?.table : nil }
    }

    /// 与目录此刻的表键对得上的表:在手的;没有就在主线程外从落盘的文件映射回来或建一份(或等正在建的那一次)。
    /// `.settled` 时目录还在一批批写、手上的上一份又不旧,就先用上一份。目录读不了、建的途中被放掉时 nil。
    /// 建好时目录已经又动了(扫描正写着)就再建一次;第三次建好的照用(那时的目录还在变,与装着模型时扫描途中
    /// 按当时的 `musicSongs` 算一样)。
    static func table(for catalog: LibraryCatalog, freshness: Freshness = .current) async -> DiscoveryFeatureTable? {
        let id = ObjectIdentifier(catalog)
        var built: DiscoveryFeatureTable?
        var admission: LibraryPassGate.Ticket?
        var attempts = 0
        while attempts < 3 {
            guard let key = await Task.detached(priority: .userInitiated, operation: { try? catalog.discoveryTableKey() }).value
            else { return nil }
            let ticket = freshness == .current ? LibraryPasses.gate.begin(as: passName) : admission
            let (cached, task) = state.withLock { state -> (DiscoveryFeatureTable?, Task<DiscoveryFeatureTable?, Never>?) in
                if let entry = state.entry, entry.matches(catalog, key) { return (entry.table, nil) }
                if freshness != .current, let entry = state.entry, entry.catalog === catalog {
                    let age = entry.installedAt.duration(to: .now).components
                    let seconds = Double(age.seconds) + Double(age.attoseconds) / 1e18
                    if DiscoveryTableFreshnessPolicy.mayUsePrevious(
                        changedAt: key.changedAt, now: state.now?() ?? Date(), previousAge: seconds
                    ) {
                        state.previousAnswers += 1
                        return (entry.table, nil)
                    }
                }
                if let building = state.building, building.catalog == id { return (nil, building.task) }
                guard let ticket else { return (nil, nil) }
                let generation = state.generation
                let task = Task.detached(priority: freshness == .current ? .userInitiated : .utility) {
                    defer { ticket.finish() }
                    return build(catalog, expected: key, generation: generation)
                }
                state.building = Building(catalog: id, generation: generation, task: task)
                return (nil, task)
            }
            if let cached { return cached }
            guard let task else {
                // 被动的界面要建一份:落盘的那份对得上就不用建;不然等轮到自己。在共用的那次建表之外等,用户点的不受影响。
                let generation = state.withLock { $0.generation }
                let mapped = await Task.detached(priority: .utility) { mapBack(catalog, expected: key, generation: generation) }.value
                if let mapped { return mapped }
                admission = LibraryPasses.gate.beginIfFree(as: passName)
                if admission == nil {
                    if freshness == .unhurried, let entry = state.withLock({ $0.entry }), entry.catalog === catalog { return entry.table }
                    admission = await LibraryPasses.gate.admit(freshness == .settled ? .awaited : .refreshing, as: passName)
                }
                guard admission != nil else { return nil }
                continue
            }
            attempts += 1
            admission = nil
            built = await waitCancellably(for: task)
            guard built != nil, !Task.isCancelled else { return nil }
        }
        return built
    }

    /// 等建表的结果;自己被取消时立刻回 nil(建表照样做完,下一次就有)。Siri 的预算到了要能马上收手。
    private static func waitCancellably(for task: Task<DiscoveryFeatureTable?, Never>) async -> DiscoveryFeatureTable? {
        let wait = TableWait()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                wait.install(continuation)
                Task.detached { wait.finish(await task.value) }
            }
        } onCancel: {
            wait.finish(nil)
        }
    }

    /// 只放行一次的结果:建好、或等的人被取消,先到的那个算。
    private final class TableWait: Sendable {
        private struct State: Sendable {
            var continuation: CheckedContinuation<DiscoveryFeatureTable?, Never>?
            var finished = false
            var value: DiscoveryFeatureTable?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func install(_ continuation: CheckedContinuation<DiscoveryFeatureTable?, Never>) {
            let ready = state.withLock { state -> (finished: Bool, value: DiscoveryFeatureTable?) in
                if state.finished { return (true, state.value) }
                state.continuation = continuation
                return (false, nil)
            }
            if ready.finished { continuation.resume(returning: ready.value) }
        }

        func finish(_ value: DiscoveryFeatureTable?) {
            let continuation = state.withLock { state -> CheckedContinuation<DiscoveryFeatureTable?, Never>? in
                guard !state.finished else { return nil }
                state.finished = true
                state.value = value
                defer { state.continuation = nil }
                return state.continuation
            }
            continuation?.resume(returning: value)
        }
    }

    /// 取表,在主线程外跑 `body`。表取不到、`body` 抛错、途中被取消时 nil(调用方当「答不了」,不是「没有」:
    /// 取消时引擎给的是空列表,不能当答案)。
    static func compute<T: Sendable>(
        _ catalog: LibraryCatalog,
        freshness: Freshness = .current,
        _ body: @escaping @Sendable (MusicDiscoveryCatalogPass) throws -> T
    ) async -> T? {
        guard !state.withLock({ $0.refusesForTesting }),
              let table = await table(for: catalog, freshness: freshness), !Task.isCancelled else { return nil }
        let pass = MusicDiscoveryCatalogPass(table: table, catalog: catalog)
        let worker = Task.detached(priority: .userInitiated) { () -> T? in
            let job = HeavyJobLedger.begin("discovery.pass")
            defer { HeavyJobLedger.end(job) }
            do {
                let value = try body(pass)
                return Task.isCancelled ? nil : value
            } catch {
                plog("🧭 discovery from the catalog failed: \(error)")
                return nil
            }
        }
        let value = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        return Task.isCancelled ? nil : value
    }

    /// 落盘的那份与 `expected` 对得上就映射回来,不读曲库。
    private static func mapBack(
        _ catalog: LibraryCatalog, expected: LibraryCatalogDiscoveryKey, generation: UInt64
    ) -> DiscoveryFeatureTable? {
        let started = ContinuousClock.now
        guard let identity = expected.identity,
              let mapped = DiscoveryFeatureTable.openPersisted(at: fileURL, identity: identity, key: expected.revision),
              !Task.isCancelled, state.withLock({ $0.generation }) == generation else { return nil }
        return install(mapped, key: expected, catalog: catalog, generation: generation, mapped: true, started: started)
    }

    /// 落盘的那份与 `expected` 对得上就映射回来;不然在目录的一个版本里建一份(键是那个版本的),写成落盘的文件。
    private static func build(
        _ catalog: LibraryCatalog, expected: LibraryCatalogDiscoveryKey, generation: UInt64
    ) -> DiscoveryFeatureTable? {
        let job = HeavyJobLedger.begin("discovery.table")
        defer { HeavyJobLedger.end(job) }
        let id = ObjectIdentifier(catalog)
        let started = ContinuousClock.now
        defer {
            state.withLock { state in
                if let building = state.building, building.catalog == id, building.generation == generation {
                    state.building = nil
                }
            }
        }
        let current = { !Task.isCancelled && state.withLock { $0.generation } == generation }
        if let mapped = mapBack(catalog, expected: expected, generation: generation) { return mapped }
        guard current() else { return nil }
        let built: (columns: DiscoveryFeatureColumns, key: LibraryCatalogDiscoveryKey)?
        do {
            built = try catalog.discoveryFeatureColumns(isCancelled: { !current() })
        } catch {
            plog("🧭 discovery table from the catalog: read failed: \(error)")
            return nil
        }
        guard let built, current() else { return nil }
        let written: DiscoveryFeatureTable?
        if let identity = built.key.identity {
            written = try? DiscoveryFeatureTable.writePersisted(
                built.columns, to: fileURL, identity: identity, key: built.key.revision
            )
        } else {
            // 导入没做完、分组整库重建做到一半:这一份只在这个进程里用(进程标记),不留给以后。
            written = try? DiscoveryFeatureTable.writeMapped(
                built.columns, to: fileURL, revision: UInt64(bitPattern: built.key.revision)
            )
        }
        guard let table = written ?? (try? built.columns.makeTable()) else { return nil }
        return install(table, key: built.key, catalog: catalog, generation: generation, mapped: false, started: started)
    }

    private static func install(
        _ table: DiscoveryFeatureTable, key: LibraryCatalogDiscoveryKey, catalog: LibraryCatalog, generation: UInt64,
        mapped: Bool, started: ContinuousClock.Instant
    ) -> DiscoveryFeatureTable? {
        let stored = state.withLock { state -> Bool in
            if mapped { state.mapBacks += 1 } else { state.builds += 1 }
            guard state.generation == generation else { return false }
            state.entry = Entry(catalog: catalog, catalogID: ObjectIdentifier(catalog), key: key, table: table, installedAt: .now)
            return true
        }
        let elapsed = started.duration(to: .now).components
        let milliseconds = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
        plog("🧭 discovery table from the catalog: \(mapped ? "mapped back, " : "")\(table.count) songs, "
             + "\(table.byteCount / 1_024) KiB\(table.isMapped ? " mapped" : "")\(key.identity == nil ? " (not kept)" : ""), "
             + "revision \(key.revision), \(milliseconds) ms\(stored ? "" : " (released meanwhile)")")
        return stored ? table : nil
    }
}

/// 歌曲模型不在内存里时的一次推荐:目录建的特征表上打分、排名(与装着模型时同一份代码,`MusicDiscoveryRows`),
/// 只把中选的那几十首按 id 从目录取出来(`.visibleMusic`,内存里 `musicSongs` 的那一组)。
struct MusicDiscoveryCatalogPass: Sendable {
    let table: DiscoveryFeatureTable
    let catalog: LibraryCatalog

    var rows: TableDiscoveryRows { TableDiscoveryRows(table) }

    /// 位置 → 歌。这一刻目录里已经没有的跳过(表建好之后被删掉的)。
    func results(_ candidates: [MusicDiscoveryEngine.Candidate]) throws -> [MusicDiscoveryResult] {
        guard !candidates.isEmpty else { return [] }
        let ids = candidates.map { table.ids[$0.position] }
        var songsByID: [String: Song] = [:]
        for song in try catalog.songs(ids: ids, scope: .visibleMusic) { songsByID[song.id] = song }
        return zip(candidates, ids).compactMap { candidate, id in
            songsByID[id].map { MusicDiscoveryResult(song: $0, score: candidate.score, reasons: candidate.reasons.reasons) }
        }
    }

    /// 同 `MusicDiscoveryEngine.similarSongs(to:in:history:limit:)`。
    func similarSongs(
        to seed: Song, recentIDs: Set<String>, excluding excluded: Set<String>, limit: Int
    ) throws -> [MusicDiscoveryResult] {
        let ranked = try results(MusicDiscoveryEngine.similarCandidates(
            to: seed, index: table, recentIDs: recentIDs, excluding: excluded, limit: max(limit * 4, 60)
        ))
        return MusicDiscoveryEngine.mixed(seed: seed, sources: [ranked], limit: limit, limits: .similarList)
    }

    /// 同 `MusicDiscoveryEngine.dailyRecommendations(from:limit:isCancelled:)`,种子在表里认。
    func dailyRecommendations(
        from snapshot: MusicDiscoveryEngine.RecommendationSnapshot, limit: Int,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws -> [MusicDiscoveryResult] {
        guard limit > 0, !isCancelled() else { return [] }
        let input = snapshot.makeInput(rows: rows)
        let candidates = recommendationCandidates(input: input, limit: max(limit * 3, limit), isCancelled: isCancelled)
        guard !isCancelled() else { return [] }
        return MusicDiscoveryEngine.dailyOrder(try results(candidates), now: input.now, limit: limit, isCancelled: isCancelled)
    }

    /// 同 `MusicDiscoveryEngine.songRadio(from:in:history:limit:now:)`:每日推荐(24 首)补位。
    func songRadio(
        from seed: Song, snapshot: MusicDiscoveryEngine.RecommendationSnapshot, recentMonthIDs: Set<String>,
        excluding excluded: Set<String>, limit: Int
    ) throws -> [MusicDiscoveryResult] {
        guard seed.isPlayable else { return [] }
        guard limit > 1 else {
            return [MusicDiscoveryResult(song: seed, score: .greatestFiniteMagnitude, reasons: [.libraryPick])]
        }
        let fallbacks = try dailyRecommendations(from: snapshot, limit: 24)
        let ranked = try results(MusicDiscoveryEngine.radioCandidates(
            from: seed, index: table, recentMonthIDs: recentMonthIDs, excluding: excluded, limit: limit, now: snapshot.now
        ))
        return MusicDiscoveryEngine.radioQueue(seed: seed, ranked: ranked, fallbacks: fallbacks, excluding: excluded, limit: limit)
    }

    /// 同 `HomeHeroRecommendationPolicy.songCandidates`,曲库那一份是这张表:`ranked` 之外挑中的按 id 从目录取。
    func heroSongCandidates(
        ranked: [Song], excludedSongIDs: Set<String>, theme: HomeHeroRecommendationTheme, minimumCount: Int,
        day: Int, round: Int, previous: Set<String>, isCancelled: () -> Bool
    ) throws -> [Song] {
        let positions = HomeHeroRecommendationPolicy.songCandidatePositions(
            ranked: ranked, libraryCount: table.count, libraryID: { table.ids[$0] },
            libraryIsPlayable: { table.playable[$0] }, libraryYear: { table.year[$0] },
            excludedSongIDs: excludedSongIDs, theme: theme, minimumCount: minimumCount, day: day, round: round,
            previous: previous, isCancelled: isCancelled
        )
        let libraryIDs = positions.filter { $0 >= ranked.count }.map { table.ids[$0 - ranked.count] }
        var songsByID: [String: Song] = [:]
        for song in try catalog.songs(ids: libraryIDs, scope: .visibleMusic) { songsByID[song.id] = song }
        return positions.compactMap { $0 < ranked.count ? ranked[$0] : songsByID[table.ids[$0 - ranked.count]] }
    }

    /// `recommendations(from:limit:isCancelled:)` 在整张表在手时走的那条路(装着模型时大曲库没有缓存的表会分页打分,
    /// 结果与整表相同 —— `MusicDiscoveryEngineEquivalenceTests` 两条路都对着同一份参照)。
    private func recommendationCandidates(
        input: MusicDiscoveryEngine.RecommendationInput, limit: Int, isCancelled: @Sendable () -> Bool
    ) -> [MusicDiscoveryEngine.Candidate] {
        let rows = rows
        guard limit > 0, rows.count > 0, !isCancelled() else { return [] }
        guard let seedPositionByID = MusicDiscoveryEngine.seedPositions(of: input.seedIDs, in: rows, isCancelled: isCancelled)
        else { return [] }
        guard !seedPositionByID.isEmpty else {
            return MusicDiscoveryEngine.coldStartCandidates(
                in: rows, excluding: input.excludedSongIDs, limit: limit, now: input.now, isCancelled: isCancelled
            )
        }
        let seedPositions = input.seedIDs.compactMap { seedPositionByID[$0] }
        guard !isCancelled() else { return [] }
        return MusicDiscoveryEngine.indexRecommendations(
            index: table, seedPositions: seedPositions, input: input, rows: rows, limit: limit, isCancelled: isCancelled
        )
    }
}

extension MusicDiscoveryEngine {
    /// 歌曲模型不在内存里时的推荐输入:与 `recommendationSnapshot(in:)` 同样的最近播放、播放记录与不喜欢,只是不带
    /// 整份音乐(种子在目录建的特征表里认)。
    @MainActor
    static func catalogRecommendationSnapshot(
        in library: MusicLibrary, history: PlayHistoryStore = .shared, now: Date = Date()
    ) -> RecommendationSnapshot {
        RecommendationSnapshot(
            songs: [],
            recentSongs: library.recentlyPlayedSongs(limit: 12),
            historyEntries: history.musicEntries,
            now: now,
            excludedSongIDs: library.dislikedSongIDs
        )
    }

    /// `similarSongs(to:in:)` 在目录此刻答得了、建好的表与目录此刻的版本对得上时在这里算
    /// (打分在主线程上,与装着模型时一样;中选的几十首按 id 读目录);表还没建好时先给空结果并在主线程外把表建起来,下一次就有。
    @MainActor
    static func similarSongsNow(
        to seed: Song, in library: MusicLibrary, history: PlayHistoryStore, limit: Int
    ) -> [MusicDiscoveryResult]? {
        guard let catalog = library.discoveryCatalogNow else { return nil }
        guard let table = MusicDiscoveryCatalogTable.cachedTable(for: catalog) else {
            Task { _ = await MusicDiscoveryCatalogTable.table(for: catalog) }
            if MusicDiscoveryCatalogTable.isRefusingForTesting
                || (try? catalog.songCount(.visibleMusic)) ?? .max > LibraryScale.maxMaterializedRows {
                return []
            }
            return nil
        }
        let recentIDs = Set(history.entries(in: .month).map(\.songID))
        return try? MusicDiscoveryCatalogPass(table: table, catalog: catalog)
            .similarSongs(to: seed, recentIDs: recentIDs, excluding: library.dislikedSongIDs, limit: limit)
    }
}
