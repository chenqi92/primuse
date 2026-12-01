import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 夹具里「互相矛盾」的专辑标题的共同前缀(合成字符串,不是真实标题)。
private let contradictionPrefix = "zz-synthetic-contradiction-"

/// 写入失败自愈(`healLocalizedIndexesAfterCorruptWrite`)一次隔离全部六条本地化索引;其中没问题的要在后台一条一条补回来、
/// 验证过再用,真的不一致的留在隔离名单里(见 `LibraryCatalog+IndexRequalification.swift`)。
///
/// 造故障的办法:K1 的测试用「建索引与读索引用两套比较」,那样六条索引全坏,分不出谁该回来。这里用同名比较替换 GRDB 的
/// 本地化比较,它对绝大多数字符串与平常一样,只有「两个都带 `contradictionPrefix` 的不同字符串」时不论谁在前都答「降序」,
/// 与真机上自相矛盾的那一对同一个性质。这样的字符串只出现在专辑标题里,于是只有按专辑标题建的 `album_title` 与
/// `song_sort_album` 在这套比较下**重建之后仍然**不一致,其余四条一致。
/// 为什么一定会报「缺行」:在索引里找键 p 时 SQLite 把索引里的条目 q 与 p 比,两个都带前缀就恒为「q 大于 p」,于是对带前缀的
/// 键二分一路向左,只有恰好落在那条固定路径上的几行(约 log2 条)能找到自己,四十行里其余的都找不到;
/// 改一行、删一行时找不到旧条目就是 `SQLITE_CORRUPT`,`integrity_check` 报「row N missing from index X」。
@Suite("Library catalog localized index requalification", .serialized)
struct LibraryCatalogIndexRequalificationTests {
    /// 与夹具建库时的系统版本不同:打开时拆掉本地化索引、用下面这套比较重建。
    static let system = "Version 98 (Build REQ)"
    /// 本地化比较之外建索引的先后(`LibraryCatalogSchema.localizedIndexBuildOrder`)里没问题的四条。
    static let healthyOrder = ["song_sort_title", "artist_name", "song_sort_artist", "song_sort_fileName"]
    static let faultyOrder = ["album_title", "song_sort_album"]
    static let healthy = Set(healthyOrder)
    static let faulty = Set(faultyOrder)
    static let everything = LibraryCatalogSchema.localizedIndexNames

    struct StopPass: Error {}

    static let contradictory = DatabaseCollation(LibraryCatalogSchema.localizedCollation) { lhs, rhs in
        if lhs == rhs { return .orderedSame }
        if lhs.hasPrefix(contradictionPrefix), rhs.hasPrefix(contradictionPrefix) { return .orderedDescending }
        return lhs < rhs ? .orderedAscending : .orderedDescending
    }

    struct Fixture {
        let temporary: TemporaryCatalog
        let songs: [Song]
        var contradictory: [Song] { songs.filter { $0.albumTitle?.hasPrefix(contradictionPrefix) == true } }
    }

    static func makeSong(_ index: Int, albumTitle: String, title: String) -> Song {
        Song(id: "req-\(index)", title: title, albumID: albumTitle, albumTitle: albumTitle,
             artistName: "synthetic artist \(index % 7)", trackNumber: 1, duration: 200, fileFormat: .flac,
             filePath: "d\(index)/f\(index).flac", sourceID: "s", dateAdded: Date(timeIntervalSinceReferenceDate: 100))
    }

    /// 四十首平常的歌(十张专辑)与四十首专辑标题互相矛盾的歌,用平常的比较写进目录后关闭。
    static func makeFixture() throws -> Fixture {
        var songs: [Song] = []
        for index in 0..<40 {
            songs.append(makeSong(index, albumTitle: "synthetic album \(index / 4)", title: "synthetic title \(index)"))
        }
        for index in 40..<80 {
            songs.append(makeSong(index, albumTitle: "\(contradictionPrefix)\(index)", title: "synthetic other title \(index)"))
        }
        let temporary = try TemporaryCatalog()
        try temporary.catalog.apply(upserts: songs)
        temporary.catalog.close()
        return Fixture(temporary: temporary, songs: songs)
    }

    static func open(
        _ fixture: Fixture, systemVersion: String = LibraryCatalogIndexRequalificationTests.system
    ) throws -> LibraryCatalog {
        try LibraryCatalog(
            path: fixture.temporary.path, locale: .current, systemVersion: systemVersion,
            extraPrepare: { db in db.add(collation: contradictory) }
        )
    }

    /// 换了系统版本打开(拆掉旧索引),再按矛盾的比较把六条都建出来:没验证过,与「写入先于验证」的情形一样。
    static func openWithRebuiltIndexes(_ fixture: Fixture) throws -> LibraryCatalog {
        let catalog = try open(fixture)
        #expect(try catalog.buildPendingSortIndexes())
        #expect(try LibraryCatalogIndexQuarantineTests.present(catalog) == everything)
        return catalog
    }

    /// 改每一首矛盾标题歌的歌名:这首歌所在专辑的那一行跟着重写,在 `album_title` 里找旧条目,按上面的原理一定会撞上缺行。
    /// (实测:只剩 `song_sort_album` 时同一笔写入不报错 —— 它是表达式索引,旧条目找不到时 SQLite 不当成损坏,
    /// 只有 `integrity_check` 查得出它不一致。所以要「写入失败」的测试都得有 `album_title` 在。)
    static func retitled(_ fixture: Fixture, version: Int) -> [Song] {
        fixture.contradictory.map { song in
            var changed = song
            changed.title = "\(song.title) v\(version)"
            return changed
        }
    }

    static func failingWrite(_ catalog: LibraryCatalog, _ upserts: [Song]) throws -> Error {
        var failure: Error?
        do {
            try catalog.apply(upserts: upserts)
        } catch {
            failure = error
        }
        let error = try #require(failure)
        #expect(LibraryCatalogWriteFailure.isIndexCorruption(error))
        return error
    }

    /// 走到「未验证的索引让写入失败 → 自愈(六条全拆、全部列进重验名单)→ 同一笔写入重试成功」之后。
    static func healedCatalog(_ fixture: Fixture) throws -> (catalog: LibraryCatalog, corruption: Error) {
        let catalog = try openWithRebuiltIndexes(fixture)
        let corruption = try failingWrite(catalog, retitled(fixture, version: 1))
        #expect(try catalog.healLocalizedIndexesAfterCorruptWrite(corruption))
        try catalog.apply(upserts: retitled(fixture, version: 1))
        return (catalog, corruption)
    }

    static func state(_ catalog: LibraryCatalog) throws -> LibraryCatalog.IndexRequalificationState {
        try catalog.pool.read { db in try LibraryCatalog.requalificationState(in: db) }
    }

    static func rootPages(_ catalog: LibraryCatalog) throws -> [String: Int] {
        try catalog.pool.read { db -> [String: Int] in
            var pages: [String: Int] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT name, rootpage FROM sqlite_master WHERE type = 'index'") {
                let name: String = row["name"]
                let page: Int = row["rootpage"]
                if LibraryCatalogSchema.localizedIndexNames.contains(name) { pages[name] = page }
            }
            return pages
        }
    }

    /// 四个重验键一个都不在(没有状态,也不是空串)。
    static func expectNoRequalificationMeta(_ catalog: LibraryCatalog) throws {
        let keys = [
            LibraryCatalog.MetaKey.requalifyIdentity, LibraryCatalog.MetaKey.requalifyNames,
            LibraryCatalog.MetaKey.requalifyAttempts, LibraryCatalog.MetaKey.requalifyCurrent,
        ]
        for key in keys {
            let value = try catalog.pool.read { db in try LibraryCatalog.metaValue(key, in: db) }
            #expect(value == nil, "\(key)")
        }
    }

    /// 每一种排序都返回每一行(有没有索引都一样)。
    static func expectEveryRowOrdered(_ catalog: LibraryCatalog, count: Int) throws {
        #expect(try catalog.songCount(.everything) == count)
        for order in LibrarySongSortOrder.allCases {
            let list = try catalog.songRowList(order: order, scope: .everything, includeAggregates: true)
            #expect(list.rowids.count == count, "order \(order.rawValue)")
        }
    }

    // MARK: - 测试

    @Test("A write that fails before any verification heals; the healthy indexes come back and only the faulty ones stay out")
    func healthyIndexesComeBackAfterAHeal() throws {
        let fixture = try Self.makeFixture()
        let count = fixture.songs.count
        let catalog = try Self.openWithRebuiltIndexes(fixture)

        let corruption = try Self.failingWrite(catalog, Self.retitled(fixture, version: 1))
        try Self.expectEveryRowOrdered(catalog, count: count)

        var healed: [LibraryCatalog.LocalizedIndexQuarantine] = []
        #expect(try catalog.healLocalizedIndexesAfterCorruptWrite(corruption, onQuarantined: { healed.append($0) }))
        #expect(Set(healed.map(\.name)) == Self.everything)
        #expect(healed.allSatisfy { $0.reason == .writeFailure })
        let afterHeal = try Self.state(catalog)
        #expect(afterHeal.names == Self.everything)
        #expect(afterHeal.attempts.isEmpty)
        #expect(afterHeal.current == nil)
        #expect(try LibraryCatalogIndexQuarantineTests.present(catalog).isEmpty)
        #expect(try !catalog.hasPendingSortIndexes())
        #expect(try catalog.hasPendingIndexRequalification())
        #expect(try catalog.hasPendingIndexMaintenance())

        // 同一笔写入重试成功;这之前、之后每种排序都返回每一行。
        try catalog.apply(upserts: Self.retitled(fixture, version: 1))
        try Self.expectEveryRowOrdered(catalog, count: count)

        var verdicts: [LibraryCatalog.LocalizedIndexQuarantine] = []
        var reported: [LibraryCatalog.LocalizedIndexRequalification] = []
        let results = try catalog.requalifyLocalizedIndexesIfNeeded(
            onResult: { reported.append($0) }, onQuarantined: { verdicts.append($0) }
        )
        #expect(results == reported)
        #expect(results.filter(\.restored).map(\.name) == Self.healthyOrder)
        #expect(results.filter { !$0.restored }.map(\.name) == Self.faultyOrder)
        #expect(results.filter { !$0.restored }.allSatisfy { $0.detail != "-" })
        #expect(verdicts.map(\.name) == Self.faultyOrder)
        #expect(verdicts.allSatisfy { $0.reason == .verification && !$0.detail.isEmpty })

        #expect(try LibraryCatalogIndexQuarantineTests.present(catalog) == Self.healthy)
        #expect(try catalog.quarantinedLocalizedIndexNames() == Self.faulty)
        for name in Self.healthyOrder { #expect(try catalog.sortIndexIsAvailable(named: name)) }
        for name in Self.faultyOrder { #expect(try !catalog.sortIndexIsAvailable(named: name)) }
        let afterPass = try Self.state(catalog)
        #expect(afterPass.names.isEmpty)
        #expect(afterPass.current == nil)
        #expect(afterPass.attempts == Dictionary(uniqueKeysWithValues: Self.everything.map { ($0, 1) }))
        #expect(try !catalog.hasPendingIndexRequalification())
        #expect(try !catalog.hasPendingIndexMaintenance())
        try Self.expectEveryRowOrdered(catalog, count: count)
        // 隔离的拆掉了,别的写入照常。
        try catalog.apply(upserts: Self.retitled(fixture, version: 2))

        // 第二遍什么也不做:没有重建(根页不变)、次数不变。
        let pages = try Self.rootPages(catalog)
        #expect(try catalog.requalifyLocalizedIndexesIfNeeded().isEmpty)
        #expect(try Self.rootPages(catalog) == pages)
        #expect(try Self.state(catalog) == afterPass)
    }

    @Test("Stopping after the build resumes at the check; stopping before the build changes nothing")
    func killSimulation() throws {
        let fixture = try Self.makeFixture()
        var catalog = try Self.healedCatalog(fixture).catalog

        // 在 a 之前停:名单、隔离、索引都原样。
        let before = try Self.state(catalog)
        #expect(try catalog.requalifyLocalizedIndexesIfNeeded(isCancelled: { true }).isEmpty)
        #expect(try Self.state(catalog) == before)
        #expect(try LibraryCatalogIndexQuarantineTests.present(catalog).isEmpty)
        #expect(try catalog.quarantinedLocalizedIndexNames() == Self.everything)

        // 在 a 之后、b 之前被杀:索引在、记号在、次数记了一次。
        var stopped = false
        do {
            try catalog.requalifyLocalizedIndexesIfNeeded(afterBuild: { _ in throw StopPass() })
        } catch is StopPass {
            stopped = true
        }
        #expect(stopped)
        let killed = try Self.state(catalog)
        #expect(killed.current == "song_sort_title")
        #expect(killed.attempts == ["song_sort_title": 1])
        #expect(killed.names == Self.everything)
        #expect(try LibraryCatalogIndexQuarantineTests.present(catalog) == ["song_sort_title"])
        #expect(try !catalog.quarantinedLocalizedIndexNames().contains("song_sort_title"))
        #expect(try catalog.hasPendingIndexRequalification())
        catalog.close()

        // 重新打开(同一个排序身份):从 b 接着做,不重建、次数不再加。
        catalog = try Self.open(fixture)
        #expect(try Self.state(catalog) == killed)
        let results = try catalog.requalifyLocalizedIndexesIfNeeded()
        #expect(results.first?.name == "song_sort_title")
        #expect(results.first?.restored == true)
        #expect(results.first?.buildMilliseconds == 0)
        #expect(results.filter(\.restored).map(\.name) == Self.healthyOrder)
        #expect(results.filter { !$0.restored }.map(\.name) == Self.faultyOrder)
        #expect(try LibraryCatalogIndexQuarantineTests.present(catalog) == Self.healthy)
        #expect(try catalog.quarantinedLocalizedIndexNames() == Self.faulty)
        let finished = try Self.state(catalog)
        #expect(finished.current == nil)
        #expect(finished.names.isEmpty)
        #expect(finished.attempts["song_sort_title"] == 1)
        try Self.expectEveryRowOrdered(catalog, count: fixture.songs.count)
    }

    @Test("A write that fails while an index is built but unverified drops only that index and succeeds on the retry")
    func theBuiltButUnverifiedIndexIsTheSuspect() throws {
        let fixture = try Self.makeFixture()
        let catalog = try Self.healedCatalog(fixture).catalog

        // 停在 album_title 刚建好(它是不一致的那一条;排在它前面的 song_sort_title 已经验证过、回来了)。
        // 用它而不用 song_sort_album:改一行时在普通列的索引里找不到旧条目,SQLite 报索引损坏;`song_sort_album`
        // 是表达式索引(`coalesce(albumTitle, '')`),同样找不到却不报错(实测),只有验证查得出它。
        var stopped = false
        do {
            try catalog.requalifyLocalizedIndexesIfNeeded(afterBuild: { name in
                if name == "album_title" { throw StopPass() }
            })
        } catch is StopPass {
            stopped = true
        }
        #expect(stopped)
        let untouched: Set = ["song_sort_title"]
        let waiting: Set = ["artist_name", "song_sort_artist", "song_sort_album", "song_sort_fileName"]
        #expect(try LibraryCatalogIndexQuarantineTests.present(catalog) == untouched.union(["album_title"]))
        #expect(try Self.state(catalog).current == "album_title")
        let pages = try Self.rootPages(catalog)

        let corruption = try Self.failingWrite(catalog, Self.retitled(fixture, version: 2))
        var healed: [LibraryCatalog.LocalizedIndexQuarantine] = []
        #expect(try catalog.healLocalizedIndexesAfterCorruptWrite(corruption, onQuarantined: { healed.append($0) }))
        #expect(healed.map(\.name) == ["album_title"])
        #expect(healed.allSatisfy { $0.reason == .writeFailure })

        // 别的索引原样(同一个根页,没有重建),还没轮到的照旧等着。
        #expect(try LibraryCatalogIndexQuarantineTests.present(catalog) == untouched)
        let after = try Self.rootPages(catalog)
        for name in untouched { #expect(after[name] == pages[name]) }
        #expect(try catalog.quarantinedLocalizedIndexNames() == waiting.union(["album_title"]))
        let state = try Self.state(catalog)
        #expect(state.current == nil)
        #expect(state.names == waiting)

        // 同一笔写入重试成功。
        try catalog.apply(upserts: Self.retitled(fixture, version: 2))
        try Self.expectEveryRowOrdered(catalog, count: fixture.songs.count)

        // 嫌疑是定论,不再重验;还没轮到的继续:没问题的回来,`song_sort_album` 验证不过。
        let results = try catalog.requalifyLocalizedIndexesIfNeeded()
        #expect(results.map(\.name) == ["artist_name", "song_sort_artist", "song_sort_album", "song_sort_fileName"])
        #expect(results.filter { !$0.restored }.map(\.name) == ["song_sort_album"])
        #expect(try LibraryCatalogIndexQuarantineTests.present(catalog) == Self.healthy)
        #expect(try catalog.quarantinedLocalizedIndexNames() == Self.faulty)
        #expect(try Self.state(catalog).attempts["album_title"] == 1)
    }

    @Test("A write that needs two heals (first the suspect, then the rest) lands on the third attempt")
    func twoHealsForOneWrite() throws {
        let fixture = try Self.makeFixture()
        let catalog = try Self.openWithRebuiltIndexes(fixture)
        // 一条健康的索引「已建、未验证」,真正的元凶是另外两条(它们都还在)。
        try catalog.pool.write { db in
            try LibraryCatalog.saveRequalificationState(
                LibraryCatalog.IndexRequalificationState(
                    names: ["song_sort_title"], attempts: ["song_sort_title": 1], current: "song_sort_title"
                ),
                in: db
            )
        }
        let writes = Self.retitled(fixture, version: 1)

        let first = try Self.failingWrite(catalog, writes)
        var firstHeal: [LibraryCatalog.LocalizedIndexQuarantine] = []
        #expect(try catalog.healLocalizedIndexesAfterCorruptWrite(first, onQuarantined: { firstHeal.append($0) }))
        #expect(firstHeal.map(\.name) == ["song_sort_title"])
        #expect(try LibraryCatalogIndexQuarantineTests.present(catalog) == Self.everything.subtracting(["song_sort_title"]))
        #expect(try Self.state(catalog).current == nil)

        let second = try Self.failingWrite(catalog, writes)
        var secondHeal: [LibraryCatalog.LocalizedIndexQuarantine] = []
        #expect(try catalog.healLocalizedIndexesAfterCorruptWrite(second, onQuarantined: { secondHeal.append($0) }))
        #expect(Set(secondHeal.map(\.name)) == Self.everything.subtracting(["song_sort_title"]))
        #expect(try LibraryCatalogIndexQuarantineTests.present(catalog).isEmpty)

        try catalog.apply(upserts: writes)
        // 这之后没有可拆的了:再来一次同样的错误交还给原来的失败处理。
        #expect(try !catalog.healLocalizedIndexesAfterCorruptWrite(second))

        // 嫌疑(定论)不回来;其余的在重验名单里,健康的回来、矛盾的留在隔离里。
        let state = try Self.state(catalog)
        #expect(state.names == Self.everything.subtracting(["song_sort_title"]))
        let results = try catalog.requalifyLocalizedIndexesIfNeeded()
        #expect(results.filter(\.restored).map(\.name) == ["artist_name", "song_sort_artist", "song_sort_fileName"])
        #expect(try catalog.quarantinedLocalizedIndexNames() == Self.faulty.union(["song_sort_title"]))
        try Self.expectEveryRowOrdered(catalog, count: fixture.songs.count)
    }

    @Test("An index that was requalified twice is not offered a third time")
    func attemptsAreBounded() throws {
        let fixture = try Self.makeFixture()
        let (catalog, corruption) = try Self.healedCatalog(fixture)
        let first = try catalog.requalifyLocalizedIndexesIfNeeded()
        #expect(first.filter(\.restored).map(\.name) == Self.healthyOrder)

        // 之后又来一笔让写入失败的新标题:四条回来的又被自愈拆掉(验证隔离的两条不是新隔离的,不进名单)。
        var second: [LibraryCatalog.LocalizedIndexQuarantine] = []
        #expect(try catalog.healLocalizedIndexesAfterCorruptWrite(corruption, onQuarantined: { second.append($0) }))
        #expect(Set(second.map(\.name)) == Self.healthy)
        #expect(try Self.state(catalog).names == Self.healthy)
        let again = try catalog.requalifyLocalizedIndexesIfNeeded()
        #expect(again.filter(\.restored).map(\.name) == Self.healthyOrder)
        let counted = try Self.state(catalog)
        #expect(counted.attempts.filter { Self.healthy.contains($0.key) }.values.allSatisfy { $0 == 2 })
        #expect(counted.attempts.filter { Self.faulty.contains($0.key) }.values.allSatisfy { $0 == 1 })

        // 第三次自愈:这四条已经重验过两次,不再提供;不再有后台工作,索引也不重建。
        #expect(try catalog.healLocalizedIndexesAfterCorruptWrite(corruption))
        let final = try Self.state(catalog)
        #expect(final.names.isEmpty)
        #expect(final.attempts == counted.attempts)
        #expect(try !catalog.hasPendingIndexRequalification())
        #expect(try !catalog.hasPendingIndexMaintenance())
        #expect(try catalog.requalifyLocalizedIndexesIfNeeded().isEmpty)
        #expect(try LibraryCatalogIndexQuarantineTests.present(catalog).isEmpty)
        #expect(try catalog.quarantinedLocalizedIndexNames() == Self.everything)
    }

    @Test("An index that a verification quarantined is known bad and never offered for requalification")
    func verificationQuarantinesAreFinal() throws {
        let fixture = try Self.makeFixture()
        let catalog = try Self.openWithRebuiltIndexes(fixture)
        let verification = try #require(try catalog.verifyLocalizedIndexesIfNeeded())
        #expect(Set(verification.quarantined) == Self.faulty)
        #expect(try !catalog.hasPendingIndexRequalification())

        // 之后一次写入失败自愈:健康的四条进名单,验证隔离的两条不进。
        var healed: [LibraryCatalog.LocalizedIndexQuarantine] = []
        #expect(try catalog.healLocalizedIndexesAfterCorruptWrite(
            LibraryCatalogWriteFailure.makeCorruptIndexErrorForTesting(), onQuarantined: { healed.append($0) }
        ))
        #expect(Set(healed.map(\.name)) == Self.healthy)
        #expect(try Self.state(catalog).names == Self.healthy)
        let results = try catalog.requalifyLocalizedIndexesIfNeeded()
        #expect(results.map(\.name) == Self.healthyOrder)
        #expect(results.allSatisfy { $0.restored })
        let state = try Self.state(catalog)
        #expect(state.attempts["album_title"] == nil)
        #expect(state.attempts["song_sort_album"] == nil)
        #expect(try catalog.quarantinedLocalizedIndexNames() == Self.faulty)
        #expect(try LibraryCatalogIndexQuarantineTests.present(catalog) == Self.healthy)
    }

    @Test("An identity change clears the requalification state together with the quarantine")
    func identityChangeClearsTheState() throws {
        let fixture = try Self.makeFixture()
        var catalog = try Self.healedCatalog(fixture).catalog
        var stopped = false
        do {
            try catalog.requalifyLocalizedIndexesIfNeeded(afterBuild: { _ in throw StopPass() })
        } catch is StopPass {
            stopped = true
        }
        #expect(stopped)
        #expect(try Self.state(catalog).current != nil)
        catalog.close()

        catalog = try LibraryCatalog(path: fixture.temporary.path, systemVersion: Self.system + " next")
        #expect(catalog.localizedIndexDropAtOpen != nil)
        #expect(try Self.state(catalog) == LibraryCatalog.IndexRequalificationState())
        #expect(try catalog.quarantinedLocalizedIndexNames().isEmpty)
        #expect(try !catalog.hasPendingIndexRequalification())
        try Self.expectNoRequalificationMeta(catalog)
        // 新身份下索引重新有一次机会:全部补建。
        #expect(try catalog.hasPendingSortIndexes())
        #expect(try catalog.buildPendingSortIndexes())
        #expect(try LibraryCatalogIndexQuarantineTests.present(catalog) == Self.everything)
    }

    @Test("A catalog whose writes never fail has no requalification state and does no requalification work")
    func cleanCatalogDoesNothing() throws {
        let fixture = try Self.makeFixture()
        let catalog = try LibraryCatalog(path: fixture.temporary.path)
        #expect(try !catalog.hasPendingIndexRequalification())
        let pages = try Self.rootPages(catalog)
        #expect(try catalog.requalifyLocalizedIndexesIfNeeded().isEmpty)
        #expect(try Self.rootPages(catalog) == pages)
        #expect(try Self.state(catalog) == LibraryCatalog.IndexRequalificationState())
        try Self.expectNoRequalificationMeta(catalog)
    }
}
