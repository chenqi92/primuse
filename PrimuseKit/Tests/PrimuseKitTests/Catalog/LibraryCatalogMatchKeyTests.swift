import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 歌单占位按存下来的标题主体键(`song.matchKey`,索引 `song_match`)找歌(`LibraryCatalog+MatchKeys.swift`):
/// 与整库现算给出同样的行;只在键可信时走索引(修订号接力、指纹、后台验证);验证被杀后接着做。
/// 例子里的标题都是合成的(Latin 词加 "Syn" 之类的前缀,汉字、谚文、假名只用一两个字)。
///
/// 指纹的覆盖值与抓语句用的慢语句日志都是进程里共用的设置:这一套串行跑,用完还原。
@Suite("Library catalog stored match keys", .serialized)
struct LibraryCatalogMatchKeyTests {
    private final class Statements: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []

        func append(_ sql: String) { lock.withLock { seen.append(sql) } }
        var all: [String] { lock.withLock { seen } }
    }

    static func song(_ id: String, title: String, artist: String? = nil, duration: Double = 200,
                     path: String? = nil, source: String = "a") -> Song {
        Song(id: id, title: title, artistName: artist, duration: duration, fileFormat: .flac,
             filePath: path ?? "Music/\(id).flac", sourceID: source)
    }

    static func serverItem(_ path: String) -> String? { ServerPlaylistIdentity.serverItemID(fromFilePath: path) }

    /// `stored` 为 false 时强制走整库现算(与索引那条路对照)。
    static func read(
        _ catalog: LibraryCatalog, _ query: LibraryPlaylistMatchQuery,
        limit: Int = LibraryScale.maxMaterializedRows, stored: Bool = true
    ) throws -> LibraryPlaylistMatchCandidates? {
        try catalog.readingOneVersion { version in
            try version.playlistMatchCandidates(
                query, serverItemID: serverItem, coreTitle: ExternalTrackMatchPolicy.normalizedCoreTitle,
                limit: limit, coreTitleIsStoredKeyFunction: stored
            )
        }.value
    }

    static func query(_ title: String, artist: String = "Kai", duration: Double = 200) -> LibraryPlaylistMatchQuery {
        LibraryPlaylistMatchQuery(subjects: [.init(title: title, artists: [artist], duration: duration)])
    }

    static func meta(_ catalog: LibraryCatalog, _ key: String) throws -> String? {
        try catalog.pool.read { db in try LibraryCatalog.metaValue(key, in: db) }
    }

    static func storedKeys(_ catalog: LibraryCatalog) throws -> [(title: String, key: String)] {
        try catalog.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT s.rowid, s.title, s.matchKey FROM song s ORDER BY s.rowid").map { row in
                (title: row[1] as String, key: row[2] as String)
            }
        }
    }

    // MARK: - 与整库现算相同

    @Test("The index path returns exactly what the walk over every title returns")
    func indexAgreesWithTheWalk() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        var songs = (0..<200).map { index in
            Self.song(String(format: "s%03d", index), title: index % 40 == 0 ? "Syn Night" : "Syn Filler \(index)",
                      artist: index % 80 == 0 ? "Kai" : "Other \(index)", source: index % 4 == 0 ? "b" : "a")
        }
        songs += [
            // 繁体与简体(全角括号里的是注记)。
            Self.song("t-trad", title: "\u{570B}\u{8A9E}\u{FF08}\u{7B2C}3\u{9996}\u{FF09}", artist: "Zhou", duration: 240),
            Self.song("t-simple", title: "\u{56FD}\u{8BED}", artist: "Zhou", duration: 241),
            // 全角拉丁字母与大小写。
            Self.song("t-full", title: "\u{FF33}\u{FF39}\u{FF2E} \u{FF2E}IGHT", artist: "Kai"),
            // 版本后缀:同一个主体,版本标记不同,匹配器不选。
            Self.song("t-live", title: "Syn Night (Live)", artist: "Kai"),
            Self.song("t-remix", title: "Syn Night [Remix Syn]", artist: "Kai"),
            Self.song("t-plain-suffix", title: "Syn Night (Part 2)", artist: "Kai"),
            // NUL:列里存成 U+FFFD,原文在 `extra` 里。主体里的 NUL 与 U+FFFD 都被归一化去掉,所以键里没有它们。
            Self.song("t-nul-inside", title: "Syn\0Night", artist: "Kai"),
            Self.song("t-nul-end", title: "Syn Night\0", artist: "Kai"),
            Self.song("t-fffd", title: "Syn\u{FFFD}Night", artist: "Kai"),
            Self.song("t-nul-other", title: "Syn\0Other Title", artist: "Kai"),
            // 同一个主体的两种规范等价写法(谚文音节与字母序列、带浊点的假名与合成的假名)。
            Self.song("t-hangul-nfc", title: "\u{D55C}\u{AE00}", artist: "Han"),
            Self.song("t-hangul-nfd", title: "\u{1112}\u{1161}\u{11AB}\u{1100}\u{1173}\u{11AF}", artist: "Han"),
            Self.song("t-kana-nfc", title: "\u{304C}\u{304E}", artist: "Han"),
            Self.song("t-kana-nfd", title: "\u{304B}\u{3099}\u{304D}\u{3099}", artist: "Han"),
            // 服务器条目。
            Self.song("m-server-1", title: "Other", path: "/songs/item-1.mp3", source: "nav"),
            Self.song("m-server-1b", title: "Other copy", path: "/songs/item-1.mp3", source: "nav"),
        ]
        try catalog.apply(upserts: songs)
        try catalog.apply(upserts: [], deletingIDs: ["s040"])
        try catalog.setSourceEnabled(false, sourceID: "b")
        let query = LibraryPlaylistMatchQuery(
            ids: ["s007", "s100", "missing-id"],
            serverItems: ["nav": ["item-1"]],
            subjects: [
                .init(title: "Syn Night", artists: ["Kai"], duration: 200),
                .init(title: "\u{570B}\u{8A9E}", artists: ["Zhou"], duration: 240),
                .init(title: "\u{D55C}\u{AE00}", artists: ["Han"], duration: 200),
                .init(title: "\u{304C}\u{304E}", artists: [], duration: nil),
            ]
        )
        let viaIndex = try #require(try Self.read(catalog, query))
        let viaWalk = try #require(try Self.read(catalog, query, stored: false))
        #expect(viaIndex.usedMatchKeyIndex, "the stored keys are trusted on a catalog written through the API")
        #expect(!viaWalk.usedMatchKeyIndex)
        #expect(viaIndex.songs.map(\.id) == viaWalk.songs.map(\.id), "same rows, same order")
        #expect(viaIndex.sourcesWithSongs == viaWalk.sourcesWithSongs)
        let ids = Set(viaIndex.songs.map(\.id))
        for expected in ["t-trad", "t-simple", "t-full", "t-nul-inside", "t-nul-end", "t-fffd", "s000", "s007", "s100",
                         "m-server-1", "m-server-1b"] {
            #expect(ids.contains(expected), "\(expected) is a candidate")
        }
        for refused in ["t-live", "t-remix", "t-nul-other", "s040"] {
            #expect(!ids.contains(refused), "\(refused) is not a candidate")
        }
    }

    @Test("A core shared by more rows than the limit is not complete: nil on both paths")
    func tooManyHitsIsNil() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: (0..<30).map { Self.song("same\($0)", title: "Syn Same Name", artist: "Kai") })
        let query = Self.query("Syn Same Name")
        #expect(try Self.read(catalog, query, limit: 5) == nil)
        #expect(try Self.read(catalog, query, limit: 5, stored: false) == nil)
        #expect(try Self.read(catalog, query, limit: 100)?.songs.count == 30)
        #expect(try Self.read(catalog, query, limit: 100)?.usedMatchKeyIndex == true)
    }

    @Test("Many rows with the same core are read in batches; only the hits count against the limit")
    func sameCoreManyRows() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: (0..<1_300).map { index in
            Self.song("i\(index)", title: "Syn Intro (Part \(index))", artist: index == 700 ? "Kai" : "Artist \(index % 97)",
                      duration: 100 + Double(index % 50))
        })
        let viaIndex = try #require(try Self.read(catalog, Self.query("Syn Intro", duration: 100 + Double(700 % 50)), limit: 100))
        let viaWalk = try #require(try Self.read(catalog, Self.query("Syn Intro", duration: 100 + Double(700 % 50)), limit: 100, stored: false))
        #expect(viaIndex.usedMatchKeyIndex)
        #expect(viaIndex.songs.map(\.id) == viaWalk.songs.map(\.id))
        #expect(viaIndex.songs.map(\.id) == ["i700"])
    }

    @Test("The closing question: the sources with songs equal the old aggregate's keys, disabled ones included")
    func sourcesWithSongs() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: [
            Self.song("a1", title: "Syn One", source: "a"), Self.song("b1", title: "Syn Two", source: "b"),
            Self.song("c1", title: "Syn Three", source: "c"), Self.song("c2", title: "Syn Four", source: "c"),
        ])
        try catalog.setSourceEnabled(false, sourceID: "b")
        try catalog.apply(upserts: [], deletingIDs: ["c1", "c2"])
        let oldAggregate = try catalog.pool.read { db -> Set<String> in
            let rows = try Row.fetchAll(
                db, sql: "SELECT source.id, COUNT(*) FROM song s JOIN source ON source.key = s.sourceKey GROUP BY s.sourceKey"
            )
            return Set(rows.map { $0[0] as String })
        }
        let answer = try #require(try Self.read(catalog, Self.query("Syn One")))
        #expect(answer.sourcesWithSongs == oldAggregate)
        #expect(answer.sourcesWithSongs == ["a", "b"], "a disabled source counts; a source whose rows are all gone does not")
    }

    // MARK: - 执行计划

    @Test("The index statement searches song_match and never scans the song table; the walk statement is not issued")
    func planSearchesTheMatchKeyIndex() throws {
        let temporary = try TemporaryCatalog()
        try temporary.catalog.apply(upserts: (0..<60).map { Self.song("p\($0)", title: "Syn Plan \($0 % 6)", artist: "Kai") })
        let statements = Statements()
        SlowStatementLogTesting.install(LibraryCatalogSlowStatementLog(threshold: 0) { _, _, sql in
            statements.append(sql)
        })
        defer { SlowStatementLogTesting.uninstall() }
        // 新开一份句柄:连接是在装上日志之后准备的,语句才抓得到。
        let traced = try LibraryCatalog(path: temporary.path)
        defer { traced.close() }
        let answer = try #require(try Self.read(traced, Self.query("Syn Plan 3")))
        #expect(answer.usedMatchKeyIndex)

        let byKey = Set(statements.all.filter { $0.contains("matchKey IN (") })
        #expect(!byKey.isEmpty, "the index statement ran")
        for sql in byKey {
            let placeholders = sql.filter { $0 == "?" }.count
            let arguments = StatementArguments(Array(repeating: DatabaseValue.null, count: placeholders))
            let plan = try traced.pool.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: arguments).map { $0["detail"] as String }
            }
            let description = plan.joined(separator: " | ")
            #expect(plan.contains { $0.contains("song_match") }, "searches the match key index: \(description)")
            #expect(!plan.contains { $0.hasPrefix("SCAN") }, "scans the song table: \(description)")
        }
        #expect(
            !statements.all.contains { $0.contains("SELECT s.rowid, s.title FROM song s ORDER BY s.rowid") },
            "the walk over every title was not issued"
        )
    }

    // MARK: - 接力与指纹

    @Test("A write through the normal API keeps the index path; a write by an older build breaks it until verified")
    func theChain() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: [Self.song("c1", title: "Syn Chain One"), Self.song("c2", title: "Syn Chain Two")])
        #expect(try Self.read(catalog, Self.query("Syn Chain One"))?.usedMatchKeyIndex == true)
        #expect(try !catalog.hasPendingMatchKeyWork())

        // 本版的写:改标题、增、删,每次都经 `bumpRevision`,记号接着走。
        try catalog.apply(upserts: [Self.song("c1", title: "Syn Chain Renamed"), Self.song("c3", title: "Syn Chain Three")],
                          deletingIDs: ["c2"])
        try catalog.setSourceEnabled(false, sourceID: "a")
        let renamed = try #require(try Self.read(catalog, Self.query("Syn Chain Renamed")))
        #expect(renamed.usedMatchKeyIndex)
        #expect(renamed.songs.map(\.id) == ["c1"])
        #expect(try catalog.hasPendingMatchKeyWork() == false)

        // 旧版的写:标题改了、修订号动了,不碰记号、不重算键。
        try catalog.pool.write { db in
            try db.execute(sql: "UPDATE song SET title = 'Syn Chain Elder' WHERE id = 'c3'")
            try db.execute(sql: "UPDATE catalogMeta SET value = CAST(CAST(value AS INTEGER) + 1 AS TEXT) WHERE key = 'revision'")
        }
        let afterOldBuild = try #require(try Self.read(catalog, Self.query("Syn Chain Elder")))
        #expect(!afterOldBuild.usedMatchKeyIndex, "the chain is broken: the walk answers")
        #expect(afterOldBuild.songs.map(\.id) == ["c3"], "the walk sees the new title, which the stale key would have missed")
        #expect(try catalog.hasPendingMatchKeyWork())
        #expect(try catalog.hasPendingSortIndexes(), "the idle maintenance is told")

        var verification: LibraryCatalog.MatchKeyVerification?
        #expect(try catalog.runMatchKeyWork(onVerified: { verification = $0 }))
        #expect(verification?.rewritten == 1)
        let verified = try #require(try Self.read(catalog, Self.query("Syn Chain Elder")))
        #expect(verified.usedMatchKeyIndex)
        #expect(verified.songs.map(\.id) == ["c3"])
        #expect(try !catalog.hasPendingSortIndexes())
    }

    @Test("A changed fingerprint (the system's folding changed) sends the lookup to the walk until the keys are verified again")
    func theFingerprint() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: [Self.song("f1", title: "Syn Finger One")])
        let real = LibraryCatalog.matchKeyFingerprint
        #expect(real.count == 16 && real.allSatisfy { $0.isHexDigit }, "a short hash of the probe outputs")
        #expect(try Self.read(catalog, Self.query("Syn Finger One"))?.usedMatchKeyIndex == true)

        LibraryCatalog.matchKeyFingerprintOverrideForTesting.withLock { $0 = "feedface00000000" }
        defer { LibraryCatalog.matchKeyFingerprintOverrideForTesting.withLock { $0 = nil } }
        #expect(try Self.read(catalog, Self.query("Syn Finger One"))?.usedMatchKeyIndex == false)
        #expect(try catalog.hasPendingMatchKeyWork())
        #expect(try catalog.runMatchKeyWork())
        #expect(try Self.meta(catalog, "matchKeys.verified")?.hasPrefix("feedface00000000:") == true)
        #expect(try Self.read(catalog, Self.query("Syn Finger One"))?.usedMatchKeyIndex == true)
        // 新指纹下本版的写照样接力。
        try catalog.apply(upserts: [Self.song("f2", title: "Syn Finger Two")])
        #expect(try Self.read(catalog, Self.query("Syn Finger Two"))?.usedMatchKeyIndex == true)

        LibraryCatalog.matchKeyFingerprintOverrideForTesting.withLock { $0 = nil }
        #expect(try Self.read(catalog, Self.query("Syn Finger Two"))?.usedMatchKeyIndex == false, "back to the real fingerprint: unverified")
    }

    /// 每次同步歌单都要按标题主体找一遍跨源候选:按键的索引找与按标题筛,都与原来「整库逐首解出来比」的答案相同(同样的行、同样的先后)。
    @Test("Songs by core title come from the index or a title pass, and equal a walk over every song")
    func songsByCoreTitle() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let titles = ["Paper Boat", "Paper Boat (Live)", "PAPER BOAT", "晚风（第3首）", "晚风", "Caf\u{E9}", "Cafe\u{301}", "Tide\0One", "Tide\u{FFFD}One", "", "Lantern"]
        try catalog.apply(upserts: (0..<1_400).map { index in
            let title = index < 90 || index.isMultiple(of: 37) ? titles[index % titles.count] : "Other \(index)"
            return Song(id: "core-\(index)", title: title, artistName: "Mira Sol", duration: 100, fileFormat: .flac,
                        filePath: "Music/\(index).flac", sourceID: index.isMultiple(of: 3) ? "off" : "on")
        })
        try catalog.setSourceEnabled(false, sourceID: "off")
        let asked = Set(["Paper Boat", "晚风", "Caf\u{E9}", "Tide\0One", "", "Nowhere"].map(ExternalTrackMatchPolicy.normalizedCoreTitle))
        func check(usesIndex: Bool) throws {
            for scope in [LibrarySongScope.visible, .everything, LibrarySongScope(sourceID: "off", includesDisabledSources: true), LibrarySongScope(sourceID: "on")] {
                var walked: [Song] = []
                try catalog.forEachSong(scope) { _, song in
                    if asked.subtracting([""]).contains(ExternalTrackMatchPolicy.normalizedCoreTitle(song.title)) { walked.append(song) }
                    return true
                }
                let found = try #require(try catalog.songs(matchingCoreTitles: asked, scope: scope))
                #expect(found.usedMatchKeyIndex == usesIndex)
                #expect(found.titlesRead == (usesIndex ? 0 : try catalog.songCount(scope)))
                #expect(found.songs == walked)
                #expect(!walked.isEmpty)
            }
        }
        try check(usesIndex: true)
        LibraryCatalog.matchKeyFingerprintOverrideForTesting.withLock { $0 = "feedface00000000" }
        defer { LibraryCatalog.matchKeyFingerprintOverrideForTesting.withLock { $0 = nil } }
        try check(usesIndex: false)
        let cancelled = try catalog.songs(matchingCoreTitles: asked, scope: .visible, isCancelled: { true })
        #expect(cancelled == nil)
    }

    /// 逐张落地的歌单共用一份整源对照:一张张问出来的与每张各走一遍整源的相同,整源只走一遍。
    @Test("Server items resolve from one walk of the source, exactly as a walk per playlist would")
    func serverItemsFromOneWalk() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let paths = ["/songs/item-%d.flac", "/items/item-%d.mp3", "/songs/caf\u{E9} %d.flac", "/songs/.hidden%d", "/songs/item-%d", "/books/12/item-%d.m4b"]
        try catalog.apply(upserts: (0..<4_700).map { index in
            // 几个写法会认成同一个条目:取库内第一首。
            Song(id: "row-\(index)", title: "Lantern \(index)", duration: 100, fileFormat: .flac,
                 filePath: paths[index % paths.count].replacingOccurrences(of: "%d", with: "\(index % 1_900)"),
                 sourceID: index.isMultiple(of: 4) ? "elsewhere" : "server")
        })
        try catalog.apply(upserts: [], deletingIDs: ["row-1", "row-3000"])
        func walkingPerPlaylist(_ wanted: Set<String>) throws -> [String: String] {
            var found: [String: String] = [:]
            try catalog.forEachSongIdentity(.source("server")) { _, id, filePath in
                if let item = ServerPlaylistIdentity.serverItemID(fromFilePath: filePath), wanted.contains(item), found[item] == nil { found[item] = id }
                return true
            }
            return found
        }
        let rows = try #require(try catalog.serverItemRows(sourceID: "server"))
        #expect(rows.count > 3_000)
        let playlists = (0..<30).map { list in
            Set((0..<120).map { "item-\((list * 61 + $0 * 17) % 2_400)" } + ["caf\u{E9} \(list)", "cafe\u{301} \(list + 40)", ".hidden\(list)", "nowhere-\(list)", ""])
        }
        for wanted in playlists {
            let found = try catalog.songIDs(forServerItems: wanted, in: rows, sourceID: "server")
            #expect(try found == walkingPerPlaylist(wanted))
            #expect(!found.isEmpty && found["nowhere-1"] == nil)
        }
        #expect(catalog.walkedRows.identities == (try catalog.songCount(LibrarySongScope(sourceID: "server", includesDisabledSources: true))))
        #expect(catalog.walkedRows.songs == 0)
        #expect(try catalog.serverItemRows(sourceID: "server", isCancelled: { true }) == nil)
        // 建好之后删掉、换到别的源的行不再算数。
        let first = try #require(try catalog.songIDs(forServerItems: ["item-7"], in: rows, sourceID: "server")["item-7"])
        try catalog.apply(upserts: [], deletingIDs: [first])
        #expect(try catalog.songIDs(forServerItems: ["item-7"], in: rows, sourceID: "server")["item-7"] != first)
        #expect(try catalog.songIDs(forServerItems: ["item-7"], in: rows, sourceID: "gone").isEmpty)
    }

    @Test("The stored key is the NFC form of the core title, and the fingerprint covers that function")
    func keyFunction() {
        for title in ["Syn Title", "Syn Title (Live)", "\u{570B}\u{8A9E}", "Caf\u{E9}"] {
            #expect(LibraryCatalogDerivedFields.matchKey(forTitle: title)
                == LibraryCatalogDerivedFields.columnText(ExternalTrackMatchPolicy.normalizedCoreTitle(title).precomposedStringWithCanonicalMapping))
        }
        let composed = LibraryCatalogDerivedFields.matchKey(forTitle: "\u{D55C}\u{AE00}")
        let decomposed = LibraryCatalogDerivedFields.matchKey(forTitle: "\u{1112}\u{1161}\u{11AB}\u{1100}\u{1173}\u{11AF}")
        #expect(composed.utf8.elementsEqual(decomposed.utf8), "canonically equal cores have byte-equal keys, which is what the index compares")
        #expect(LibraryCatalog.matchKeyProbeTitles.count >= 60)
    }

    // MARK: - 后台验证

    @Test("The pass rewrites wrong keys, resumes after a kill, records the meta at the end and does nothing twice")
    func theVerificationPass() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: (0..<40).map { Self.song("v\($0)", title: "Syn Verify \($0)", artist: "Kai") }
            + [Self.song("v-nul", title: "Syn\0Verify NUL", artist: "Kai"), Self.song("v-cjk", title: "\u{570B}\u{8A9E}", artist: "Kai")])
        // 第一次启动本版时的样子:没有记号;其中一些行的键是别的版本写的(这里直接写成错的)。
        try catalog.pool.write { db in
            try db.execute(sql: "UPDATE song SET matchKey = 'wrong' WHERE rowid % 3 = 0")
            try db.execute(sql: "DELETE FROM catalogMeta WHERE key = 'matchKeys.verified'")
        }
        let wrong = try Self.storedKeys(catalog).filter { $0.key == "wrong" }.count
        #expect(wrong > 5)
        #expect(try catalog.hasPendingMatchKeyWork())
        #expect(try Self.read(catalog, Self.query("Syn Verify 3"))?.usedMatchKeyIndex == false, "not verified: the walk answers")

        // 做一批就被杀。
        var asked = 0
        var finished = false
        let paused = try catalog.runMatchKeyWork(batchSize: 10, isCancelled: { asked += 1; return asked > 1 }, onVerified: { _ in finished = true })
        #expect(!paused && !finished)
        let pass = try #require(try Self.meta(catalog, "matchKeys.pass").flatMap { LibraryCatalog.MatchKeyPass(text: $0) })
        #expect(pass.fingerprint == LibraryCatalog.matchKeyFingerprint)
        #expect(pass.cursor > 0)
        #expect(try Self.meta(catalog, "matchKeys.verified") == nil, "not recorded before the end")
        let afterOneBatch = try Self.storedKeys(catalog).filter { $0.key == "wrong" }.count
        #expect(afterOneBatch > 0 && afterOneBatch < wrong, "the first batch fixed some of the rows")

        // 重新打开(杀掉之后的下一次启动),接着做完。
        catalog.close()
        let reopened = try LibraryCatalog(path: temporary.path)
        defer { reopened.close() }
        #expect(try reopened.hasPendingMatchKeyWork())
        var verification: LibraryCatalog.MatchKeyVerification?
        #expect(try reopened.runMatchKeyWork(batchSize: 10, onVerified: { verification = $0 }))
        #expect(verification?.rewritten == afterOneBatch, "only the rows the first batch had not reached")
        for row in try Self.storedKeys(reopened) {
            #expect(row.key == LibraryCatalogDerivedFields.matchKey(forTitle: row.title.replacingOccurrences(of: "\u{FFFD}", with: "\0")))
        }
        let revision = try reopened.revision()
        #expect(try Self.meta(reopened, "matchKeys.verified") == "\(LibraryCatalog.matchKeyFingerprint):\(revision)")
        #expect(try Self.meta(reopened, "matchKeys.pass") == nil)
        #expect(try !reopened.hasPendingMatchKeyWork())
        #expect(try Self.read(reopened, Self.query("Syn Verify 3"))?.usedMatchKeyIndex == true)
        #expect(try Self.read(reopened, Self.query("Syn Verify NUL"))?.songs.map(\.id) == ["v-nul"])

        // 第二遍什么也不做。
        var again = false
        #expect(try reopened.runMatchKeyWork(onVerified: { _ in again = true }))
        #expect(!again)
        #expect(try reopened.revision() == revision)
    }

    @Test("A write by an older build in the middle of a pass makes the pass start again")
    func anOlderBuildWritesDuringThePass() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: (0..<60).map { Self.song("w\($0)", title: "Syn Restart \($0)", artist: "Kai") })
        try catalog.pool.write { db in try db.execute(sql: "DELETE FROM catalogMeta WHERE key = 'matchKeys.verified'") }
        var asked = 0
        _ = try catalog.runMatchKeyWork(batchSize: 10, isCancelled: { asked += 1; return asked > 2 })
        let twoBatches = try #require(try Self.meta(catalog, "matchKeys.pass").flatMap { LibraryCatalog.MatchKeyPass(text: $0) })
        try catalog.pool.write { db in
            try db.execute(sql: "UPDATE catalogMeta SET value = CAST(CAST(value AS INTEGER) + 1 AS TEXT) WHERE key = 'revision'")
        }
        asked = 0
        _ = try catalog.runMatchKeyWork(batchSize: 10, isCancelled: { asked += 1; return asked > 1 })
        let restarted = try #require(try Self.meta(catalog, "matchKeys.pass").flatMap { LibraryCatalog.MatchKeyPass(text: $0) })
        #expect(restarted.cursor < twoBatches.cursor, "the pass went back to the start: rows ahead of the cursor may have been written by the other build")
        #expect(restarted.revision == twoBatches.revision + 1)
        #expect(try catalog.runMatchKeyWork())
        #expect(try Self.read(catalog, Self.query("Syn Restart 5"))?.usedMatchKeyIndex == true)
    }

    @Test("An empty new catalog is verified from the start; the first rows keep it so")
    func newCatalogIsVerified() throws {
        let temporary = try TemporaryCatalog()
        #expect(try !temporary.catalog.hasPendingMatchKeyWork())
        #expect(try Self.meta(temporary.catalog, "matchKeys.verified")?.hasPrefix(LibraryCatalog.matchKeyFingerprint) == true)
        try temporary.catalog.apply(upserts: [Self.song("n1", title: "Syn New")])
        #expect(try !temporary.catalog.hasPendingMatchKeyWork())
    }
}
