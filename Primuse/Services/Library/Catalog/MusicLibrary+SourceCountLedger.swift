import Foundation
import PrimuseKit

// MARK: - 每源歌数账本:扫描入库的一批不在主线程上整表聚合(I1)

/// 「每个源有几首歌、几首可播放」在入库的一批落地时按这一批自己知道的行增量维护,不再每批在主线程上读一遍整个 `song` 表
/// (主线程在连接池里等读连接,等的往往就是它:十几万首的库上一次聚合几秒,两条读连接又常被别的整库读占着)。
///
/// 账本只有每个源一条记录(几 KiB),不是整库规模的集合。它的值从哪来、什么时候不能信:
/// - 播种:任何一次权威读到的值 —— 路上没有未落盘的改动时的同步聚合(`refreshSourceCounts`),或者下面的重数
///   (主线程外读、读前读后目录一点没变才收下)。没播过种,账本不答,调用方照旧读。
/// - 增量:每次 `persistSongChanges` 在落地之前就读过这些行原来的样子(`capturePrePersistSongChangeDelta`,看待写登记,
///   与聚合读到的是同一份「像内存一样」的状态),新旧两份的差就是这一批对计数的改动。
/// - 作废(值留着当「上一次的值」,不当成「没有」,可播放集合不因它缩小;请求一次重数):改名、一次写超过物化上限、
///   原来的行读不出来、同一个 id 在一批里出现两次、本机移除的歌在、镜像的对账/导入/重建计数动了、停用的源变了、源被删。
/// - 重数:主线程外 `songAndPlayableCountsBySource()` 一次读完;同一时刻只有一个在飞,后来的请求合并成一次,两次起步
///   至少隔 5 秒;只有路上的写都落了盘、读完之后读法记号(`serverSyncReadToken`)与账本的批次序号都没变才收下,
///   否则丢掉、稍后再来(扫描一直在写时就一直用增量值,直到有一个空档)。
///
/// 「可播放」的判法只有 `LibraryCatalogSongFlags.isPlayable`,与写入目录时同一个函数。账本里的可播放数只算启用的源
/// (与目录的可播放范围一样);停用的源在增量里不记,停用集合一变整本作废重数。
@MainActor
final class SourceCountLedger {
    weak var owner: MusicLibrary?
    var totals: [String: Int] = [:]
    var playable: [String: Int] = [:]
    /// `totals` 里标成「不放进资料库」的那些:看得见几首要减掉它们。
    var excluded: [String: Int] = [:]
    /// 至少有过一次权威值。没有时账本什么都不答。
    var seeded = false
    /// 此刻增量没有断过。不成立时值只是「上一次的值」。
    var valid = false
    /// 播种时镜像的对账/导入/重建计数之和:变了就说明目录被别的路径改过,账本不能再信。
    var spell = 0
    /// 每次入库的一批落地加一:重数读的途中落过一批就不收。
    var batchSerial: UInt64 = 0
    var recountTask: Task<Void, Never>?
    var recountWanted = false
    var lastRecountStart: ContinuousClock.Instant?

    init(owner: MusicLibrary) { self.owner = owner }
}

/// 一次 `persistSongChanges` 对每源歌数的改动。`isKnown` 为 false 时只有 `gainedPlayable` 可用(新来的可播放歌让它的源算有,
/// 这一半是单调的,不会算错)。
struct SourceCountDelta {
    var isKnown = false
    var totals: [String: Int] = [:]
    var playable: [String: Int] = [:]
    var excluded: [String: Int] = [:]
    var gainedPlayable: Set<String> = []

    /// 算不出来的那一种:只留「新来的可播放歌」这一半。
    static func unknown(
        upserts: [Song], disabled: Set<String>, exclusions: SpokenWordFolderRules? = nil
    ) -> SourceCountDelta {
        var delta = SourceCountDelta()
        let visibility = LibrarySongVisibility(disabledSourceIDs: disabled, exclusions: exclusions)
        for song in upserts where !delta.gainedPlayable.contains(song.sourceID)
            && LibraryCatalogSongFlags.isPlayable(song) && visibility.shows(song) {
            delta.gainedPlayable.insert(song.sourceID)
        }
        return delta
    }

    /// `previousRows`:每个 upsert 落地之前的样子(与 upserts 一一对应,没有的是 nil),`nil` 表示读不出来;
    /// `removedRows`:要删的 id 里找得到的行,`nil` 表示读不出来。`hasExclusions` 是本机移除的歌在不在;
    /// `exclusions` 是目录此刻按哪些「不放进资料库」的标签列歌(标签一换,账本随目录那一趟整本重数)。
    static func make(
        upserts: [Song], previousRows: [Song?]?, removedRows: [Song]?, hasRenames: Bool, hasExclusions: Bool,
        disabled: Set<String>, exclusions: SpokenWordFolderRules? = nil
    ) -> SourceCountDelta {
        var delta = unknown(upserts: upserts, disabled: disabled, exclusions: exclusions)
        guard !hasRenames, !hasExclusions, let previousRows, let removedRows,
              previousRows.count == upserts.count else { return delta }
        // 同一个 id 在一批里出现两次、又被同时删掉:前后状态对不上,交给重数。
        var seen = Set<String>()
        guard upserts.allSatisfy({ seen.insert($0.id).inserted }),
              removedRows.allSatisfy({ seen.insert($0.id).inserted }) else { return delta }
        func contribute(_ song: Song, _ sign: Int) {
            delta.totals[song.sourceID, default: 0] += sign
            if exclusions?.excludes(song) == true {
                delta.excluded[song.sourceID, default: 0] += sign
            } else if LibraryCatalogSongFlags.isPlayable(song), !disabled.contains(song.sourceID) {
                delta.playable[song.sourceID, default: 0] += sign
            }
        }
        for (song, previous) in zip(upserts, previousRows) {
            if let previous { contribute(previous, -1) }
            contribute(song, 1)
        }
        for row in removedRows { contribute(row, -1) }
        delta.isKnown = true
        return delta
    }
}

extension MusicLibrary {
    #if DEBUG
    /// 测试:关掉账本,入库的一批照旧在主线程上同步聚合(与账本的结果对照用)。
    static var incrementalSourceCountsForTesting = true
    /// 测试:重数两次起步的最短间隔(默认 5 秒)。
    static var sourceCountRecountSpacingForTesting: Duration?
    #endif

    private static var sourceCountsAreIncremental: Bool {
        #if DEBUG
        return incrementalSourceCountsForTesting
        #else
        return true
        #endif
    }

    private static var sourceCountRecountSpacing: Duration {
        #if DEBUG
        return sourceCountRecountSpacingForTesting ?? .seconds(5)
        #else
        return .seconds(5)
        #endif
    }

    /// 按库记(每个 App 一个库;测试里几个库各记各的)。放在静态表里是因为 `MusicLibrary.swift` 在大小基线上,类体不能再加属性;
    /// 对象释放后同一地址上的新库不能沿用旧账本,所以核对 `owner`。
    @MainActor private static var sourceCountLedgers: [ObjectIdentifier: SourceCountLedger] = [:]

    var sourceCountLedger: SourceCountLedger {
        let key = ObjectIdentifier(self)
        if let existing = Self.sourceCountLedgers[key], existing.owner === self { return existing }
        let ledger = SourceCountLedger(owner: self)
        Self.sourceCountLedgers[key] = ledger
        return ledger
    }

    private func currentSourceCountSpell() -> Int {
        guard let statistics = catalogHost?.mirror.statistics else { return 0 }
        return statistics.frozenReads + statistics.unreadableSpells + statistics.resyncs + statistics.importRuns
            + statistics.regroupings + statistics.failures
    }

    // MARK: Answering

    /// 账本里的按源总数(含停用源,路上的改动算在内);没播过种(或测试关掉了账本)时 nil,调用方照旧读。
    /// `allowingStale`:账本不可信时是否仍给上一次的值。入库每一批都问的地方(`scanSongCount`)给:主线程不为一个计数整表读,
    /// 同时请求一次重数;视图与启动时的判断(`songCountsBySourceID()`)不给 —— 它们要的是此刻的值,账本不可信时照旧读目录。
    func ledgerSongCountsBySourceID(allowingStale: Bool = true) -> [String: Int]? {
        guard Self.sourceCountsAreIncremental else { return nil }
        let ledger = sourceCountLedger
        guard ledger.seeded else { return nil }
        if ledger.valid, ledger.spell != currentSourceCountSpell() { ledger.valid = false }
        if !ledger.valid {
            requestSourceCountRecount()
            if !allowingStale { return nil }
        }
        return ledger.totals
    }

    /// 账本里各源标成「不放进资料库」的歌数;账本此刻不可信时 nil,调用方从目录读那几行。
    func ledgerExcludedSongCounts() -> [String: Int]? {
        let ledger = sourceCountLedger
        guard Self.sourceCountsAreIncremental, ledger.seeded, ledger.valid, ledger.spell == currentSourceCountSpell() else { return nil }
        return ledger.excluded
    }

    /// 曲库有多大的粗判(账本的总数之和):大库里目录事件不在主线程上读,小库照旧同步读。没播过种时为 false。
    var sourceCountLedgerIsLarge: Bool {
        guard Self.sourceCountsAreIncremental else { return false }
        let ledger = sourceCountLedger
        return ledger.seeded && ledger.totals.values.reduce(0, +) > LibraryScale.maxMaterializedRows
    }

    /// 扫描收尾那类要「此刻精确的」歌数的地方:在主线程外读(路上的改动算在内),不占主线程。nil:答不了(同以前:
    /// 有本机移除的歌、目录读法不在、读失败),调用方按「有变化」算。
    func settledSongCount(forSourceID sourceID: String) async -> Int? {
        guard deviceLocalExcludedSongIdentities.isEmpty, let lookup = lookupOutsideTheModel,
              let host = catalogHost else { return nil }
        guard let counts = try? await host.reader.read({ _ in try lookup.songCountsBySource() }) else { return nil }
        return counts[sourceID] ?? 0
    }

    // MARK: Maintaining

    /// 一批落地之后(`applyPostPersistSongChangeDelta`)用这一批的改动更新账本并发布。账本还不能信时只做单调的那一半,
    /// 请求重数;「读不出」从不让可播放集合缩小。
    func applySourceCountDelta(_ delta: SourceCountDelta) {
        guard Self.sourceCountsAreIncremental else {
            refreshSourceCounts(publishing: .lookup)
            return
        }
        let ledger = sourceCountLedger
        ledger.batchSerial &+= 1
        if ledger.valid, ledger.spell != currentSourceCountSpell() { ledger.valid = false }
        if delta.isKnown, ledger.seeded, ledger.valid {
            for (sourceID, change) in delta.totals { ledger.totals[sourceID, default: 0] += change }
            for (sourceID, change) in delta.playable { ledger.playable[sourceID, default: 0] += change }
            for (sourceID, change) in delta.excluded { ledger.excluded[sourceID, default: 0] += change }
            ledger.totals = ledger.totals.filter { $0.value > 0 }
            ledger.playable = ledger.playable.filter { $0.value > 0 }
            ledger.excluded = ledger.excluded.filter { $0.value > 0 }
            publishSourceCountLedger(ledger)
            return
        }
        if !delta.isKnown { ledger.valid = false }
        if !delta.gainedPlayable.isEmpty {
            let next = sourceIDsWithPlayableSongs.union(delta.gainedPlayable)
            if next != sourceIDsWithPlayableSongs { sourceIDsWithPlayableSongs = next }
        }
        requestSourceCountRecount()
    }

    /// 停用的源变了、源被删这类账本跟不上的变化:值留着当上一次的值,请求重数。
    func invalidateSourceCountLedger() {
        let ledger = sourceCountLedger
        ledger.valid = false
        if ledger.seeded { requestSourceCountRecount() }
    }

    /// 一次已经读到的权威值(路上没有未落盘的改动)收进账本;`publishing` 为 false 时调用方自己已经发布过。
    func seedSourceCountLedger(
        totals: [String: Int], playable: [String: Int], excluded: [String: Int], publishing: Bool
    ) {
        guard Self.sourceCountsAreIncremental else { return }
        let ledger = sourceCountLedger
        ledger.totals = totals.filter { $0.value > 0 }
        ledger.playable = playable.filter { $0.value > 0 }
        ledger.excluded = excluded.filter { $0.value > 0 }
        ledger.seeded = true
        ledger.valid = true
        ledger.spell = currentSourceCountSpell()
        if publishing { publishSourceCountLedger(ledger) }
    }

    private func publishSourceCountLedger(_ ledger: SourceCountLedger) {
        songCountBySourceID = ledger.totals
        let disabled = disabledSourceIDs
        let next = Set(ledger.playable.compactMap { $0.value > 0 && !disabled.contains($0.key) ? $0.key : nil })
        if next != sourceIDsWithPlayableSongs { sourceIDsWithPlayableSongs = next }
    }

    /// 大库里目录事件之后刷新「有可播放歌的源」:请求一次重数;小库(几千首以内)照旧同步读。
    func refreshPlayableSourcesFollowingTheCatalog() {
        if sourceCountLedgerIsLarge { requestSourceCountRecount() } else { refreshSourceIDsWithPlayableSongs() }
    }

    // MARK: Recount

    /// 请求一次主线程外的权威重数:同一时刻只有一个任务,请求合并,两次起步至少隔 `sourceCountRecountSpacing`;
    /// 没收下(路上有写、读的途中变了、读失败)就隔一个间隔再来,连续六次收不下就停(下一次请求再开始)。
    func requestSourceCountRecount() {
        guard Self.sourceCountsAreIncremental, catalogHost != nil else { return }
        let ledger = sourceCountLedger
        ledger.recountWanted = true
        // 成批删除期间一直有写入，读完也收不下（见 `recountSourceCounts`）：整表白读一遍不如等删完再来。
        guard ledger.recountTask == nil, !isRemovingInBulk else { return }
        ledger.recountTask = Task { @MainActor [weak self, weak ledger] in
            var failures = 0
            while let self, let ledger, ledger.recountWanted, failures < 6, !self.isRemovingInBulk {
                if let last = ledger.lastRecountStart {
                    let next = last + Self.sourceCountRecountSpacing
                    if ContinuousClock.now < next { try? await Task.sleep(until: next, clock: .continuous) }
                }
                guard !Task.isCancelled else { break }
                ledger.recountWanted = false
                ledger.lastRecountStart = .now
                if await self.recountSourceCounts() {
                    failures = 0
                } else {
                    failures += 1
                    ledger.recountWanted = true
                }
            }
            // 停在成批删除上的，留着这次请求，删完再开始。
            if self?.isRemovingInBulk != true { ledger?.recountWanted = false }
            ledger?.recountTask = nil
        }
    }

    /// 测试:等在飞的重数做完。
    func waitForSourceCountRecount() async {
        while let task = sourceCountLedger.recountTask { await task.value }
    }

    private func recountSourceCounts() async -> Bool {
        guard let host = catalogHost, host.revisions.isReadable, let token = await settledServerSyncRead() else { return false }
        let ledger = sourceCountLedger
        let serial = ledger.batchSerial
        guard let counts = try? await host.reader.read({ try $0.songAndPlayableCountsBySource() }) else { return false }
        // 读的途中落过一批、或目录不是读之前那个样子:这份可能是旧的,不收。
        guard serverSyncReadToken() == token, ledger.batchSerial == serial else { return false }
        seedSourceCountLedger(
            totals: counts.totals, playable: counts.playableCounts, excluded: counts.excludedCounts, publishing: true
        )
        return true
    }
}
