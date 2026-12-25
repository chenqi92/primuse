import Foundation
import os
import PrimuseKit

// MARK: - 数剩余只看还有事的那几首

/// 每次启动、每次系统后台唤醒都要知道还剩几首没读标签。以前只有把整库连逐首的账走一遍才数得出来,四十万首的真机上将近半分钟
/// 的处理器时间,而答案多半是一首不剩。现在记着哪几行还有事(`LibraryInspectionLedger`,存在曲库目录里),数的时候只读
/// 那几行、两条流水里点了名的、还没写进目录的,和账没管到的新行。读标签选批、挑只差封面的行、整源暂停、扫描完重开、重试也都只看这几行。
///
/// 账上只说「有没有事」,照目录里已经提交的行和账判;数是哪一类(本次启动暂停、等 Wi-Fi、停用的源、有声内容……)每次现算,
/// 所以那些变了不用作废它。接不上、拿不准时照旧整库数。
struct RemainingRowsTracking: Sendable {
    private typealias Source = LibraryInspectionLedger.Source

    /// 判账的是哪个程序,换了就从头看一遍。
    static let program = LibraryInspectionLedger.programStamp(image: #dsohandle)

    /// 目录里存着的那份读过没有(每次启动读一次)。
    private(set) var isLoaded = false
    private(set) var ledger: LibraryInspectionLedger?
    /// 最近一次数读了几行,是不是从头把整库看了一遍。
    private(set) var rowsRead = 0
    private(set) var readWholeLibrary = false
    /// 有事的多过上限,这一次没留账。
    private(set) var isOverLimit = false
    var maximumRows = LibraryInspectionLedger.maximumRows
    /// 从头看的那一遍每走这么多行存一次,被系统结束了下次接着走。
    var checkpointRows = 50_000
    /// 几份拷贝共用这一个,先后才不乱。
    let writer = RemainingRowsWriter()

    mutating func loadIfNeeded(from catalog: LibraryCatalog) {
        guard !isLoaded else { return }
        isLoaded = true
        guard let stored = try? catalog.inspectionLedger(), stored.program == Self.program else { return }
        ledger = stored
        writer.noteStored(stored)
    }

    /// 换成刚数完的那一趟留下的。它比手上的旧(两趟的结果倒着回来)就不换。
    mutating func adopt(_ other: RemainingRowsTracking?) {
        guard let other, other.isLoaded else { return }
        if let mine = ledger, let theirs = other.ledger, mine.cursor.isAhead(of: theirs.cursor) { return }
        self = other
    }

    /// 把要看的行交给 `body`:账接得上时只有还有事的、改过的、`pending` 点名的和新来的行,接不上就是整库;`rules` 是这次要数的
    /// 源各按哪条规则判,别的源没有改动的行不读。看完账跟着更新,`body` 叫停或者读出错时留着原来那份(或者途中记下的那份,它自己也是对的)。
    mutating func walk(
        _ catalog: LibraryCatalog, rules: [String: Int], pending: [String],
        _ body: (Song, LibraryCatalogMaintenanceRow) -> Bool
    ) throws {
        (rowsRead, readWholeLibrary, isOverLimit) = (0, false, false)
        // 一个源都没有(全停用了,或者音乐源列表一时读不出来):没有要数的。账原样留着,也不记一份哪个源都没判过的。
        guard !rules.isEmpty else { return }
        readWholeLibrary = true
        let previous = ledger
        let judged = Set(rules.keys.filter { previous?.sources[$0]?.rule == rules[$0] })
        let plan = try previous.flatMap {
            try catalog.inspectionPlan(from: $0, ofSources: judged, including: pending, limit: maximumRows)
        }
        // 位置在读行之前取:读的途中改了的,要么这一遍就看到了,要么下一次由流水点名。
        guard let cursor = try plan?.cursor ?? catalog.inspectionCursor() else {
            // 导入还没做完,记不下位置:只数,不留账。
            ledger = nil
            try catalog.forEachSongMaintenance(.everything) { _, song, row in body(song, row) }
            return
        }
        let covered = plan?.coveredThrough ?? 0
        var next = LibraryInspectionLedger(program: Self.program, cursor: cursor, coveredThrough: covered)
        // 没判过的、规则变了的、上次单独看到一半的源,各从哪一行接着单独看。
        var resumes: [String: Int32] = [:]
        for (sourceID, rule) in rules {
            let seen: Int32 = judged.contains(sourceID) ? previous?.sources[sourceID]?.reached ?? covered : 0
            if seen < covered { resumes[sourceID] = seen }
            next.sources[sourceID] = Source(rule: rule, reached: seen < covered ? seen : nil)
        }
        // 这次没有的源(停用了,或者一时读不到)照它原来的规则留着,回来时不用重看;它的行里只有这次点了名的要重新判。
        let named = Set(plan?.rowids ?? [])
        for (sourceID, source) in previous?.sources ?? [:] where rules[sourceID] == nil {
            next.sources[sourceID] = plan == nil
                ? Source(rule: source.rule)
                : Source(rule: source.rule, reached: source.reached, rowids: source.rowids.filter { !named.contains($0) })
        }
        let limit = maximumRows
        var (read, kept, isFull, stopped, sinceSaved) = (0, next.rowCount, false, false, 0)

        /// 记到上限了:先放掉这次没有的源,行最多的先放,它回来时单独看一遍;没有可放的了,这一次就不留账。
        func makeRoom() {
            while kept >= limit, !isFull {
                let absent = next.sources.filter { rules[$0.key] == nil && !$0.value.rowids.isEmpty }
                if let largest = absent.max(by: { $0.value.rowids.count < $1.value.rowids.count }) {
                    next.sources[largest.key] = nil
                    kept -= largest.value.rowids.count
                } else {
                    isFull = true
                }
            }
        }

        /// 有没有事照目录里提交了的行判:还没落库的改动落库时流水会点名,没落成就当没发生过。
        func look(_ rowid: Int32, _ song: Song, _ row: LibraryCatalogMaintenanceRow) -> Bool {
            read += 1
            if !isFull, let rule = next.rule(for: song.sourceID, at: rowid),
               MetadataBackfillService.isUnfinished(song, row, rule: rule) {
                makeRoom()
                if !isFull, next.sources[song.sourceID] != nil {
                    next.sources[song.sourceID]?.rowids.append(rowid)
                    kept += 1
                }
            }
            let keepGoing = body(song, row)
            if !keepGoing { stopped = true }
            return keepGoing
        }

        /// 从头看的时候走一段记一次。
        func noteProgress() {
            sinceSaved += 1
            guard sinceSaved >= checkpointRows else { return }
            sinceSaved = 0
            guard !isFull else { return }
            ledger = next
            writer.write(next, in: catalog)
        }

        if let plan {
            readWholeLibrary = false
            try catalog.forEachSongMaintenance(rowids: plan.rowids) { rowid, song, row in
                // 随后要单独看的那一段不在这里数两遍(按目录里的源认,不看还在路上的改动)。
                if let seen = resumes[song.sourceID], rowid > seen { return true }
                return look(rowid, song, row)
            }
            for sourceID in Array(next.sources.keys) where rules[sourceID] == nil { next.sources[sourceID]?.rowids.sort() }
            for (sourceID, seen) in resumes.sorted(by: { $0.key < $1.key }) where !stopped {
                try catalog.forEachSongMaintenance(.source(sourceID), afterRowid: seen) { rowid, song, row in
                    guard rowid <= covered else { return false }
                    next.sources[sourceID]?.reached = rowid
                    guard look(rowid, song, row) else { return false }
                    noteProgress()
                    return true
                }
                if !stopped { next.sources[sourceID]?.reached = nil }
            }
        }
        if !stopped {
            try catalog.forEachSongMaintenance(.everything, afterRowid: covered) { rowid, song, row in
                next.coveredThrough = rowid
                guard look(rowid, song, row) else { return false }
                noteProgress()
                return true
            }
        }
        (rowsRead, isOverLimit) = (read, isFull)
        if !stopped { ledger = isFull ? nil : next }
    }

    func saveIfWorthwhile(in catalog: LibraryCatalog) {
        if let ledger { writer.offer(ledger, in: catalog) }
    }
}

/// 账写进目录排在数完之后:唯一的写连接可能正被一条索引占着(建一条要几十秒,在后台还歇着建),数剩余、起补读都不等它。
/// 一份接一份按先后写,排着的只留最新的那份;没写成只是下次启动多读几行。
final class RemainingRowsWriter: Sendable {
    private struct State: Sendable {
        /// 目录里存着的,或者正排着要写的那一份。
        var latest: LibraryInspectionLedger?
        /// 排着要写进哪一份目录;nil:没有排着的。
        var target: LibraryCatalog?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "com.primuse.backfill.remaining-rows", qos: .utility)

    /// 刚从目录里读出来的那一份。
    func noteStored(_ ledger: LibraryInspectionLedger) {
        state.withLock { if $0.latest == nil { $0.latest = ledger } }
    }

    /// 旧一点的账仍然对,只是下次多读几行,所以攒够了才写。
    func offer(_ ledger: LibraryInspectionLedger, in catalog: LibraryCatalog) {
        let isWorthwhile = state.withLock { state in state.latest.map { Self.isFar(ledger, from: $0) } ?? true }
        if isWorthwhile { write(ledger, in: catalog) }
    }

    func write(_ ledger: LibraryInspectionLedger, in catalog: LibraryCatalog) {
        let isQueued = state.withLock { state -> Bool in
            let wasQueued = state.target != nil
            (state.latest, state.target) = (ledger, catalog)
            return wasQueued
        }
        guard !isQueued else { return }
        queue.async { [self] in writeOnQueue() }
    }

    private func writeOnQueue() {
        let next = state.withLock { state -> (LibraryInspectionLedger, LibraryCatalog)? in
            guard let ledger = state.latest, let catalog = state.target else { return nil }
            state.target = nil
            return (ledger, catalog)
        }
        guard let (ledger, catalog) = next else { return }
        do {
            try catalog.saveInspectionLedger(ledger)
        } catch {
            // 没写成:下一次数完再写。
            state.withLock { if $0.latest == ledger { $0.latest = nil } }
            plog("Backfill: the list of unfinished rows was not saved: \(error.localizedDescription)")
        }
    }

    private static func isFar(_ ledger: LibraryInspectionLedger, from saved: LibraryInspectionLedger) -> Bool {
        func outline(_ ledger: LibraryInspectionLedger) -> [String: [Int]] {
            ledger.sources.mapValues { [$0.rule, Int($0.reached ?? -1)] }
        }
        return saved.program != ledger.program || saved.cursor.epoch != ledger.cursor.epoch
            || outline(saved) != outline(ledger)
            || ledger.cursor.songs - saved.cursor.songs >= 2_000 || ledger.cursor.reopened - saved.cursor.reopened >= 2_000
            || ledger.coveredThrough - saved.coveredThrough >= 2_000
            || abs(ledger.rowCount - saved.rowCount) >= 1_000
    }

    #if DEBUG
    /// 测试:排着的写完了再回来。
    func settle() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { continuation.resume() }
        }
    }
    #endif
}

extension MetadataBackfillService {
    struct RemainingCountsInput: Sendable {
        var sourceIDs: Set<String>
        let bareOnlySourceIDs: Set<String>
        let containerCodecOnlySourceIDs: Set<String>
        // crash-pattern: allow library-array-property populated only by bounded status-page batch (<= LibraryScale.maxMaterializedRows) or test fixtures; live whole-library counts pass [] and stream catalog
        let songs: [Song]
        let disabledSourceIDs: Set<String>
        /// 逐首的账按块从这里取(`.memory` 下是那几套集合,`.catalog` 下是目录)。
        let maintenance: MetadataBackfillMaintenanceStore
        let sourceTransientFailureCounts: [String: Int]
        let isWaitingForWiFi: Bool
        /// 有声内容只是缺时长、缺内嵌信息时不进标签检查(`MetadataBackfillItemStatePolicy.isListed`)。
        // crash-pattern: allow song-id-collection-property bounded spoken-word/podcast episode ID subset maintained by MusicLibrary
        let spokenWordSongIDs: Set<String>
        /// 只为这个源收展示行(状态页);nil 时只算计数与展示行指纹。
        var displaySourceID: String?
        /// 目录可读时歌连同记账行从目录流式读(`forEachSongMaintenance`,叠上在途按 id 改动),不逐首点查。
        var catalog: CatalogRemainingCountsSource?
        var requiresCatalog = false
        /// 带上它就只读还有事的那几行;nil(状态页)时照旧按范围整段读。
        var tracking: RemainingRowsTracking? = nil
    }

    struct RemainingCountsComputation: Sendable {
        let remainingBySource: [String: Int]
        let deferredBySource: [String: Int]
        let statusBySource: [String: Int]
        let summaries: [String: MetadataBackfillSourceSummary]
        /// 只有 `displaySourceID` 那个源的展示行。
        let displayItems: [MetadataBackfillStatusDisplayItem]
        /// 在这趟(通常在后台执行器上的)遍历里顺带折出的展示行指纹。主 actor
        /// 只比较这一个值, 不再对成千上万条带字符串的展示行做字典相等比较。
        let displayItemsSignature: MetadataBackfillStatusSignature
        let remainingTotal: Int
        let deferredTotal: Int
        let statusTotal: Int
        let failedTotal: Int
        /// 目录读到一半出错时这一份答不了,不落地、不套用。
        var catalogUnanswered = false
        /// 数完之后的账;nil:这一趟没用账,手上那份照旧。
        var tracking: RemainingRowsTracking? = nil
    }

    // MARK: Rules

    /// 每个源按哪条规则判「还要读什么」(同 `makeRowWorkReasons`):1 只补裸行,2 只认编码。
    nonisolated static func rowRules(
        of sourceIDs: Set<String>, bareOnly: Set<String>, containerCodecOnly: Set<String>
    ) -> [String: Int] {
        sourceIDs.reduce(into: [:]) { rules, id in
            rules[id] = (bareOnly.contains(id) ? 1 : 0) | (containerCodecOnly.contains(id) ? 2 : 0)
        }
    }

    /// 这一行还有没有事:要读标签,或者要在标签检查里列出来。没事的一行对剩余数、状态页、选批都没有贡献。
    /// 用到的账位变了,`LibraryCatalogMaintenanceFlags.reopensWhenCleared` 与 `reopensWhenSet` 要跟着改。
    nonisolated static func isUnfinished(_ song: Song, _ row: LibraryCatalogMaintenanceRow, rule: Int) -> Bool {
        if !row.flags.isDisjoint(with: [.failed, .sourceIssue, .incomplete]) { return true }
        return !workReasons(
            song,
            restrictToBareRows: MetadataBackfillEligibilityPolicy.restrictsToBareRows(
                sourceUsesBareInventory: rule & 1 != 0, isStreamDescriptor: song.isStreamDescriptor
            ),
            row: row,
            containerCodecOnly: rule & 2 != 0
        ).isEmpty
    }

    // MARK: Counting

    #if DEBUG
    /// 闭包放在结构体里,不直接当锁的状态:直接放,读几千次就把栈撑爆(153 的闪退)。
    struct TestHook: Sendable { var run: (@Sendable () -> Void)? }
    /// 测试:还没落库的是哪几首定下来了、行还没读的那一刻调一次。
    nonisolated static let remainingRowsReadForTesting = OSAllocatedUnfairLock(initialState: TestHook())
    #endif

    /// 在主线程外数一遍剩余。`earlier`:还没数完的上一趟,等它完了接着它的账数 —— 以前两趟各把整库走一遍。
    nonisolated static func countRemainingRows(
        _ input: RemainingCountsInput, after earlier: Task<RemainingCountsComputation, Never>? = nil
    ) async -> RemainingCountsComputation {
        var input = input
        if let earlier {
            let finished = await earlier.value
            if !finished.catalogUnanswered { input.tracking?.adopt(finished.tracking) }
        }
        return countRemainingRowsNow(input)
    }

    /// 数一遍,只读目录。账随后另排着写,数的人不等写连接。
    nonisolated static func countRemainingRowsNow(_ input: RemainingCountsInput) -> RemainingCountsComputation {
        var input = input
        guard input.tracking != nil, let catalog = input.catalog?.catalog else { return computeRemainingCounts(input) }
        let isFirst = input.tracking?.isLoaded == false
        input.tracking?.loadIfNeeded(from: catalog)
        let startedAt = Date()
        let result = computeRemainingCounts(input)
        guard !result.catalogUnanswered, let tracking = result.tracking else { return result }
        tracking.saveIfWorthwhile(in: catalog)
        if isFirst || tracking.readWholeLibrary {
            let elapsed = Int(Date().timeIntervalSince(startedAt) * 1_000)
            plog("Backfill: counted unread songs remaining=\(result.remainingTotal) rows=\(tracking.rowsRead) wholeLibrary=\(tracking.readWholeLibrary) unfinished=\(tracking.ledger?.rowCount ?? -1) overLimit=\(tracking.isOverLimit) ms=\(elapsed)")
        }
        return result
    }

    /// 从目录读要数的行,叠上还在路上的改动,逐首交给 `visit`。这一趟没用上账时 `tracking` 变成 nil。
    nonisolated static func streamRemainingCounts(
        from source: CatalogRemainingCountsSource,
        input: RemainingCountsInput,
        tracking: inout RemainingRowsTracking?,
        visit: (Song, LibraryCatalogMaintenanceRow) -> Bool
    ) throws {
        let (sourceIDs, maintenance) = (input.sourceIDs, input.maintenance)
        let renamedTargets = CatalogSongStreamSnapshot.renamedTargets(from: source.pending)
        var seenPending = Set<String>()
        var stopped = false
        let walk = maintenance.beginWalk() // 叠账按遍历登记(见 `MetadataBackfillMaintenanceStore.Walk`)
        defer { maintenance.endWalk(walk) }
        /// 按账数的时候各源的规则。账把标成「不放进资料库」的行也判过(改回来就不用重看),数的时候再去掉。
        var countedByLedger: [String: Int]?

        func count(_ song: Song, _ row: LibraryCatalogMaintenanceRow) -> Bool {
            let current: Song
            switch source.pending[song.id] {
            case .deleted?:
                seenPending.insert(song.id)
                guard let newID = renamedTargets[song.id] else { return true }
                seenPending.insert(newID)
                var moved = song
                moved.id = newID
                current = moved
            case .present(let updated)?:
                seenPending.insert(song.id)
                guard source.hiddenFolders?.excludes(updated) != true else { return true }
                current = updated
            case .renamed?:
                seenPending.insert(song.id)
                current = song
            case .unknown?, nil:
                current = song
            }
            guard sourceIDs.contains(current.sourceID), source.admits(current) else { return true }
            let row = maintenance.overlaid(row, for: current.id, in: walk)
            // 没事的行本来就不计数,不必拿路径去比标签。
            if let rule = countedByLedger?[current.sourceID], let hiddenFolders = source.hiddenFolders,
               isUnfinished(current, row, rule: rule), hiddenFolders.excludes(current) { return true }
            let keepGoing = visit(current, row)
            if !keepGoing { stopped = true }
            return keepGoing
        }

        // 还没落库的账流水里没有:那几首点名去看,由叠账认出来,不等它落库。
        if tracking != nil, let unsaved = maintenance.unsavedIDs() {
            #if DEBUG
            remainingRowsReadForTesting.withLock { $0.run }?()
            #endif
            let rules = rowRules(of: sourceIDs, bareOnly: input.bareOnlySourceIDs, containerCodecOnly: input.containerCodecOnlySourceIDs)
            countedByLedger = rules
            try tracking?.walk(source.catalog, rules: rules, pending: source.pending.keys + unsaved) { count($0, $1) }
        } else {
            tracking = nil
            // 没有跨源在途改动且只问一个源(状态页)时按源查;否则整库按库内顺序。
            let scope = try source.catalog.everythingListed(
                sourceID: sourceIDs.count == 1 && source.pending.isEmpty ? sourceIDs.first : nil
            )
            try source.catalog.forEachSongMaintenance(scope) { _, song, row in count(song, row) }
        }
        guard !stopped, !source.pending.isEmpty else { return }
        for id in source.pending.keys.sorted() where !seenPending.contains(id) {
            guard case .present(let added)? = source.pending[id], source.hiddenFolders?.excludes(added) != true,
                  sourceIDs.contains(added.sourceID), source.admits(added) else { continue }
            if !visit(added, maintenance.row(id)) { return }
        }
    }

    // MARK: Reading only the unfinished rows

    /// 只找还有事的歌的那几趟(选批、挑只差封面的、整源暂停、扫描完重开、重试)要读哪些行。
    struct UnfinishedRows: Sendable {
        let tracking: RemainingRowsTracking
        let catalog: LibraryCatalog
        let maintenance: MetadataBackfillMaintenanceStore
        /// 要找的源各按哪条规则判。
        let rules: [String: Int]
        // crash-pattern: allow song-id-collection-property 还没写进目录的那几首(至多一两批写入),读完即弃
        let pendingIDs: [String]

        /// nil:没有账、拿不准哪几首还没落库,或者有的源没按这条规则判全,照旧整段走。要读目录,在主线程外调。
        func plan() -> LibraryInspectionPlan? {
            guard let unsaved = maintenance.unsavedIDs() else { return nil }
            var current = tracking
            current.loadIfNeeded(from: catalog)
            guard let ledger = current.ledger, ledger.covers(rules) else { return nil }
            return try? catalog.inspectionPlan(from: ledger, ofSources: Set(rules.keys), including: pendingIDs + unsaved)
        }
    }

    func unfinishedRows(
        ofSources sourceIDs: Set<String>, in catalog: LibraryCatalog, pending: [String: LibrarySongOverlay.Lookup]
    ) -> UnfinishedRows {
        UnfinishedRows(
            tracking: remainingRows, catalog: catalog, maintenance: maintenance,
            rules: Self.rowRules(of: sourceIDs, bareOnly: bareOnlySourceIDs(), containerCodecOnly: containerCodecOnlySourceIDs()),
            pendingIDs: Array(pending.keys)
        )
    }
}
