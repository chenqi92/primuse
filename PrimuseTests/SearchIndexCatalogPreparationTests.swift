import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

/// C3 第二部分:搜索索引欠着的准备在歌曲模型不在内存里时从曲库目录做(`LibrarySearchIndex.prepare(fromCatalog:…)`)。
/// 同一份曲库、同一个起点,一边拿装着时的整库数组做(`prepare(songs:…)`),一边从目录做:索引里的每一行(元数据状态、
/// 四张元数据全文表、歌词文档)逐行相同,一组查询(标题、艺人、拼音全拼与首字母、歌词原文与拼音、路径)的答案逐个相同 ——
/// 在真放掉之后、在从没装过模型的启动之后;增、改、删、本机移除之后再准备一次(这次走目录变更流水)也相同。目录答不了
/// (没确认路上的写、读的途中目录换了状态、目录里有本机移除的歌、读不了)时一行不删、标记照旧欠着;取消停在两页之间。
/// 准备本身不装模型、不读整库数组;只有目录答不了时 `prepareSearchIndexIfNeeded` 才照旧占用。
@MainActor
final class SearchIndexCatalogPreparationTests: LibraryReleasedTwinTestCase {
    override func tearDown() async throws {
        MusicLibrary.launchMaintenanceEventsForTesting = nil
        MusicLibrary.searchIndexCatalogUnavailableForTesting = false
        LibrarySearchIndex.catalogStepRowsForTesting = nil
        LibrarySearchIndex.catalogCheckedRowsForTesting = 0
        try await super.tearDown()
    }

    // MARK: Fixture

    /// 两个源的样例库,加上中文歌名(拼音、首字母)、内嵌歌词(中英文,一首在停用的源里)与 1,100 首批量的歌
    /// (整库对账要走好几页、歌词要走好几批;每 7 首一首带歌词,每 11 首一首中文名)。
    static func searchFixture(prefix: String) -> [Song] {
        var songs = fixture(prefix: prefix)
        func add(_ id: String, _ title: String, artist: String, album: String, lyrics: String?, path: String,
                 source: String = sourceA) {
            var song = Song(id: "\(prefix)-\(id)", title: title, albumTitle: album, artistName: artist, duration: 200,
                            fileFormat: .flac, filePath: path, sourceID: source, lyricsText: lyrics)
            song.dateAdded = Date(timeIntervalSince1970: 1_700_100_000 + Double(songs.count))
            songs.append(song)
        }
        add("wanfeng", "晚风", artist: "陈试声", album: "纸船集", lyrics: "窗边泛黄的纸鹤\n停在旧书页上", path: "/Music/陈试声/晚风.flac")
        add("moushouge", "某首歌", artist: "陈试声", album: "某张专辑", lyrics: "门前的小纸伞\n从黄昏撑到天明", path: "/Music/陈试声/某首歌.flac")
        add("night", "Night Drive", artist: "Ben", album: "Roads", lyrics: "neon lights along the highway\nwe keep driving",
            path: "/Music/Ben/Roads/night.flac")
        add("rainb", "Rain Song", artist: "Ada", album: "Weather", lyrics: "rainfall on the window", path: "/Share/Ada/rain.flac",
            source: sourceB)
        add("filelyric", "Lyric File Song", artist: "Cara", album: "Files", lyrics: nil, path: "/Music/Cara/filelyric.flac")
        for index in 0..<1_100 {
            let chinese = index % 11 == 0
            add(String(format: "bulk-%04d", index), chinese ? "批量歌曲\(index)" : "Bulk Track \(index)",
                artist: "Bulk Artist \(index % 37)", album: "Bulk Album \(index % 53)",
                lyrics: index % 7 == 0 ? "bulkline \(index) chorus\n第二行 \(index)" : nil,
                path: "/Music/Bulk/\(index % 53)/\(index).flac")
        }
        return songs
    }

    private static let queries = [
        "blue", "comp", "mixtape", "ada", "晚风", "wanfeng", "wf", "chenshisheng", "css", "纸鹤", "zhihe", "小纸伞", "xiaozhisan",
        "neon", "highway", "rainfall", "chorus", "bulkline 77", "piliang", "批量", "Bulk Track 1000", "Music/Ben", "Roads",
        "chapter", "renamed", "freshly", "lyricfilefixture", "新歌",
    ]

    private func makeIndex(_ name: String, store: MetadataAssetStore,
                           metadataBatch: (@Sendable (Int) async -> Void)? = nil) -> LibrarySearchIndex {
        LibrarySearchIndex(storageDirectory: directory.appendingPathComponent("\(name)-index", isDirectory: true),
                           assetStore: store, metadataBatchDidWriteForTesting: metadataBatch)
    }

    private func assetStore(_ name: String, lyricSongID: String) async -> MetadataAssetStore {
        let store = MetadataAssetStore(storageDirectory: directory.appendingPathComponent("\(name)-assets", isDirectory: true))
        _ = await store.cacheLyrics([LyricLine(timestamp: 12, text: "lyricfilefixture line one"),
                                     LyricLine(timestamp: 30, text: "歌词文件第二行")], forSongID: lyricSongID)
        return store
    }

    /// 装着模型时的那条:欠着(推进一次代次),拿整库数组做。
    private func loadedPreparation(_ index: LibrarySearchIndex, songs: [Song]) async {
        let generation = LibrarySearchIndex.persistLibraryChangePending()
        await index.prepare(songs: songs, generation: generation, sourceTypes: [:])
    }

    /// 曲库目录的那条:欠着,从这个库的目录做。
    private func catalogPreparation(
        _ index: LibrarySearchIndex, _ library: MusicLibrary
    ) async throws -> LibrarySearchIndex.CatalogPreparationOutcome {
        LibrarySearchIndex.persistLibraryChangePending()
        let source = try XCTUnwrap(library.searchIndexCatalogSource())
        return await index.prepare(fromCatalog: source, sourceTypes: [:])
    }

    /// 每个查询的答案(歌、命中类别、分数、歌词片段与时间),拿同一份歌曲快照过滤。
    private func answers(_ index: LibrarySearchIndex, songs: [Song], step: String) async throws -> [String: [String]] {
        var result: [String: [String]] = [:]
        for query in Self.queries {
            for (label, kinds) in [("all", LibrarySearchMatchKind.all), ("lyrics", Set([LibrarySearchMatchKind.lyrics]))] {
                let searched = await index.search(
                    query: query, songs: songs, albums: [], metadataRevisionKey: "c3-\(step)-\(query)-\(label)",
                    matchKinds: kinds, songLimit: 300
                )
                let output = try XCTUnwrap(searched, "\(step) \(query)")
                result["\(query) \(label)"] = ["complete=\(output.lyricsIndexComplete)"] + output.output.songResults.map {
                    "\($0.song.id)|\($0.matchKind)|\($0.score)|\($0.lyricSnippet ?? "-")|\($0.lyricTimestamp.map { "\($0)" } ?? "-")"
                }
            }
        }
        return result
    }

    private func assertSameIndex(
        _ loaded: LibrarySearchIndex, _ catalog: LibrarySearchIndex, songs: [Song], _ step: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let loadedRows = try await loaded.contentsForTesting()
        let catalogRows = try await catalog.contentsForTesting()
        XCTAssertGreaterThan(loadedRows.count, songs.count, "\(step): the index is not trivially empty", file: file, line: line)
        XCTAssertEqual(catalogRows.count, loadedRows.count, "\(step): row count", file: file, line: line)
        for (offset, (lhs, rhs)) in zip(loadedRows, catalogRows).enumerated() where lhs != rhs {
            XCTFail("\(step): row \(offset) differs\n loaded:  \(lhs.prefix(300))\n catalog: \(rhs.prefix(300))", file: file, line: line)
            break
        }
        let expected = try await answers(loaded, songs: songs, step: "\(step)-loaded")
        let actual = try await answers(catalog, songs: songs, step: "\(step)-catalog")
        for key in expected.keys.sorted() {
            XCTAssertEqual(actual[key], expected[key], "\(step): \(key)", file: file, line: line)
        }
    }

    private func releaseWhenSettled(_ library: MusicLibrary, _ step: String) async throws -> TwinBaseline {
        _ = step
        return try await releaseForReal(library)
    }

    private func events() -> [String] {
        (MusicLibrary.launchMaintenanceEventsForTesting ?? []).filter { $0.site == .searchIndex }.map(\.event)
    }

    // MARK: Equality after a real release, then after adds, edits and deletes

    func testTheCatalogPreparationEqualsTheLoadedOneAfterAReleaseAndAfterChanges() async throws {
        let prefix = "c3-equal"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.searchFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let store = await assetStore(prefix, lyricSongID: "\(prefix)-filelyric")
        // 那首靠歌词文件的歌带上文件引用,歌词签名走「file:」那一支。
        var fileLyric = try XCTUnwrap(library.song(id: "\(prefix)-filelyric"))
        fileLyric.lyricsFileName = "filelyric.lrc"
        library.replaceSongs([fileLyric])
        guard case .success = await library.persistNowAndWait() else { return XCTFail("persisted") }
        await assertShadowMatches(library, "with the lyric file")
        let loaded = makeIndex("\(prefix)-loaded", store: store)
        let fromCatalog = makeIndex("\(prefix)-catalog", store: store)

        // 一、从空索引整库准备。
        let firstSongs = library.songs
        await loadedPreparation(loaded, songs: firstSongs)
        XCTAssertFalse(LibrarySearchIndex.hasPendingPreparation)
        let before = try await releaseWhenSettled(library, "first release")
        let first = try await catalogPreparation(fromCatalog, library)
        guard case .reconciled(let songs, let removed) = first else { return XCTFail("a new index reconciles: \(first)") }
        XCTAssertEqual(songs, firstSongs.count)
        XCTAssertEqual(removed, 0)
        XCTAssertFalse(LibrarySearchIndex.hasPendingPreparation, "done: no longer owed")
        let cursor = try await fromCatalog.storedCatalogCursorForTesting()
        XCTAssertNotNil(cursor, "the feed position is recorded for the next time")
        assertNoLoadAndNoArrayRead(library, since: before, "the catalog preparation")
        try await assertSameIndex(loaded, fromCatalog, songs: firstSongs, "after a real release")

        // 二、增、改、删、本机移除;两个索引都没跟着改(它们不是库的那份),之后各自再准备一次。
        var renamed = try XCTUnwrap(library.song(id: "\(prefix)-blue-2"))
        renamed.title = "Blue Renamed"
        var moved = try XCTUnwrap(library.song(id: "\(prefix)-comp-1"))
        moved.artistName = "Someone Else"
        var gainedLyrics = try XCTUnwrap(library.song(id: "\(prefix)-bulk-0005"))
        gainedLyrics.lyricsText = "freshly written words"
        var lostLyrics = try XCTUnwrap(library.song(id: "\(prefix)-night"))
        lostLyrics.lyricsText = nil
        library.replaceSongs([renamed, moved, gainedLyrics, lostLyrics])
        let added = [
            Song(id: "\(prefix)-new-1", title: "新歌一号", albumTitle: "新专辑", artistName: "新人", duration: 199,
                 fileFormat: .flac, filePath: "/Music/New/1.flac", sourceID: Self.sourceA, lyricsText: "新歌的歌词\nfreshly sung"),
            Song(id: "\(prefix)-new-2", title: "Freshly Added", albumTitle: "New Album", artistName: "Newcomer", duration: 201,
                 fileFormat: .flac, filePath: "/Music/New/2.flac", sourceID: Self.sourceA),
        ]
        library.addSongs(added, affectedSourceIDs: [Self.sourceA], pruneMissingSongs: false)
        let deleted = [try XCTUnwrap(library.song(id: "\(prefix)-wanfeng")), try XCTUnwrap(library.song(id: "\(prefix)-bulk-0700"))]
        _ = library.deleteSongs(deleted)
        try library.removeSongsFromThisDevice([try XCTUnwrap(library.song(id: "\(prefix)-bulk-0014"))])
        guard case .success = await library.persistNowAndWait() else { return XCTFail("persisted the changes") }
        await assertShadowMatches(library, "after the changes")
        let secondSongs = library.songs
        XCTAssertNil(secondSongs.first { $0.id == "\(prefix)-bulk-0014" }, "removed from this device")
        await loadedPreparation(loaded, songs: secondSongs)
        let afterChanges = try await releaseWhenSettled(library, "second release")
        let second = try await catalogPreparation(fromCatalog, library)
        guard case .recovered(let changed, let removedRows) = second else { return XCTFail("the change feed answers: \(second)") }
        XCTAssertGreaterThanOrEqual(changed, 9, "four edits, two adds, two deletes, one removal")
        XCTAssertEqual(removedRows, 3, "two deletes and the removal")
        XCTAssertFalse(LibrarySearchIndex.hasPendingPreparation)
        assertNoLoadAndNoArrayRead(library, since: afterChanges, "the catalog preparation after the changes")
        try await assertSameIndex(loaded, fromCatalog, songs: secondSongs, "after adds, edits and deletes")

        // 三、同一个起点再走一次整库对账(没有流水位置的新索引从第一份内容开始):与装着时的整库对账相同。
        let reconciled = makeIndex("\(prefix)-reconciled", store: store)
        let loadedAgain = makeIndex("\(prefix)-loaded-again", store: store)
        await loadedPreparation(loadedAgain, songs: secondSongs)
        let third = try await catalogPreparation(reconciled, library)
        guard case .reconciled = third else { return XCTFail("a new index reconciles: \(third)") }
        try await assertSameIndex(loadedAgain, reconciled, songs: secondSongs, "a full reconciliation after the changes")
        assertNoLoadAndNoArrayRead(library, since: afterChanges, "the full reconciliation")
    }

    // MARK: A launch from persisted catalog storage

    func testAfterALaunchThatNeverLoadedTheModelTheCatalogPreparationEqualsTheLoadedOne() async throws {
        let prefix = "c3-never"
        let (source, storage) = try await launchFixture(prefix, songs: Self.searchFixture(prefix: prefix))
        let store = await assetStore(prefix, lyricSongID: "\(prefix)-filelyric")
        let library = await launch(try copyOfDirectory(storage, "\(prefix)-launch"), unloaded: true)
        try await waitUntilUsable(library)
        for _ in 0..<250 where library.readableCatalogReader == nil { try await Task.sleep(for: .milliseconds(20)) }
        let before = TwinBaseline()
        let loaded = makeIndex("\(prefix)-loaded", store: store)
        let fromCatalog = makeIndex("\(prefix)-catalog", store: store)
        await loadedPreparation(loaded, songs: source.songs)
        let outcome = try await catalogPreparation(fromCatalog, library)
        guard case .reconciled(let songs, _) = outcome else { return XCTFail("reconciled: \(outcome)") }
        XCTAssertEqual(songs, source.songs.count)
        assertNoLoadAndNoArrayRead(library, since: before, "never loaded: the catalog preparation")
        try await assertSameIndex(loaded, fromCatalog, songs: source.songs, "after a launch that never loaded the model")
    }

    func testPrepareSearchIndexIfNeededPreparesFromTheCatalogAndHoldsOnlyWhenTheCatalogCannotAnswer() async throws {
        let prefix = "c3-site"
        let (source, storage) = try await launchFixture(prefix, songs: Self.searchFixture(prefix: prefix))
        let library = await launch(try copyOfDirectory(storage, "\(prefix)-launch"), unloaded: true)
        try await waitUntilUsable(library)
        for _ in 0..<250 where library.readableCatalogReader == nil { try await Task.sleep(for: .milliseconds(20)) }
        let before = TwinBaseline()
        MusicLibrary.launchMaintenanceEventsForTesting = []
        // 自己的一份索引。App 那一份(`LibrarySearchIndex.shared`)在模拟器上留着以前每次测试写进去的歌,积到十来万行,别的
        // 用例的曲库也正往里写:这里的准备要排在它们后面,再把那十来万行一行行清掉,几分钟都做不完。
        let store = MetadataAssetStore.shared
        let index = makeIndex("\(prefix)-site", store: store)

        LibrarySearchIndex.persistLibraryChangePending()
        await library.prepareSearchIndexIfNeeded(index: index)
        XCTAssertEqual(events().count, 1)
        XCTAssertEqual(events().first, "without the song model")
        assertNoLoadAndNoArrayRead(library, since: before, "the owed preparation from the catalog")
        XCTAssertFalse(LibrarySearchIndex.hasPendingPreparation, "no longer owed")
        let loaded = makeIndex("\(prefix)-loaded", store: store)
        await loadedPreparation(loaded, songs: source.songs)
        func hits(_ answers: [String: [String]]) -> [String: Set<String>] {
            answers.mapValues { Set($0.map { $0.split(separator: "|").prefix(2).joined(separator: "|") }) }
        }
        let expected = hits(try await answers(loaded, songs: source.songs, step: "site-loaded"))
        let actual = hits(try await answers(index, songs: source.songs, step: "site-catalog"))
        for key in expected.keys.sorted() { XCTAssertEqual(actual[key], expected[key], "from the catalog: \(key)") }

        // 目录答不了:延后到下次维护,待办标记保留。
        MusicLibrary.searchIndexCatalogUnavailableForTesting = true
        MusicLibrary.launchMaintenanceEventsForTesting = []
        _ = LibrarySearchIndex.persistLibraryChangePending()
        await library.prepareSearchIndexIfNeeded(index: index)
        XCTAssertEqual(events(), ["deferred"])
        XCTAssertTrue(LibrarySearchIndex.hasPendingPreparation, "stays owed when catalog cannot answer")

        MusicLibrary.searchIndexCatalogUnavailableForTesting = false
        MusicLibrary.launchMaintenanceEventsForTesting = []
        await library.prepareSearchIndexIfNeeded(index: index)
        XCTAssertEqual(events(), ["without the song model"])
        XCTAssertFalse(LibrarySearchIndex.hasPendingPreparation, "prepared once catalog answers again")
    }

    // MARK: Cannot answer is not none

    func testWhenTheCatalogCannotAnswerNothingIsRemovedAndThePreparationStaysOwed() async throws {
        let prefix = "c3-cannot"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.searchFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let store = await assetStore(prefix, lyricSongID: "\(prefix)-filelyric")
        let loaded = makeIndex("\(prefix)-loaded", store: store)
        let fromCatalog = makeIndex("\(prefix)-catalog", store: store)
        await loadedPreparation(loaded, songs: library.songs)
        _ = try await releaseWhenSettled(library, "release")
        let first = try await catalogPreparation(fromCatalog, library)
        guard case .reconciled = first else { return XCTFail("first preparation: \(first)") }
        let gone = try XCTUnwrap(library.song(id: "\(prefix)-moushouge"))
        _ = library.deleteSongs([gone])
        guard case .success = await library.persistNowAndWait() else { return XCTFail("persisted") }
        await assertShadowMatches(library, "after the delete")
        let songs = library.songs
        let before = try await releaseWhenSettled(library, "release again")
        let base = try XCTUnwrap(library.searchIndexCatalogSource())
        let rowsBefore = try await fromCatalog.contentsForTesting()
        XCTAssertTrue(rowsBefore.contains { $0.hasPrefix("metadataSearchState|") && $0.contains("|s\(gone.id)|") })

        let calls = OSAllocatedUnfairLock(initialState: 0)
        let cases: [(String, LibrarySearchCatalogSource, String)] = [
            ("writes not confirmed", LibrarySearchCatalogSource(catalog: base.catalog, acknowledgeWrites: { false },
                                                                isExcluded: base.isExcluded),
             "the catalog did not confirm the song store's writes within 5 s"),
            ("the catalog changed state during the read", LibrarySearchCatalogSource(
                catalog: {
                    base.catalog().map { (catalog: $0.catalog, spell: $0.spell + calls.withLock { value in value += 1; return value }) }
                },
                acknowledgeWrites: base.acknowledgeWrites, isExcluded: base.isExcluded),
             "the catalog changed state during the read"),
            ("not readable", LibrarySearchCatalogSource(catalog: { nil }, acknowledgeWrites: base.acknowledgeWrites,
                                                        isExcluded: base.isExcluded),
             "the catalog is not readable"),
        ]
        for (label, source, reason) in cases {
            LibrarySearchIndex.persistLibraryChangePending()
            let outcome = await fromCatalog.prepare(fromCatalog: source, sourceTypes: [:])
            XCTAssertEqual(outcome, .cannotAnswer(reason), label)
            XCTAssertTrue(LibrarySearchIndex.hasPendingPreparation, "\(label): still owed")
            let rowsAfter = try await fromCatalog.contentsForTesting()
            XCTAssertEqual(rowsAfter, rowsBefore, "\(label): not a row removed or written")
        }
        // 目录里有本机移除的歌(本不该有):整库对账翻到它那一页就停,照旧欠着。新索引,没有流水位置。
        let fresh = makeIndex("\(prefix)-fresh", store: store)
        LibrarySearchIndex.persistLibraryChangePending()
        let excluded = LibrarySearchCatalogSource(catalog: base.catalog, acknowledgeWrites: base.acknowledgeWrites,
                                                  isExcluded: { $0.id == "\(prefix)-bulk-1000" })
        let excludedOutcome = await fresh.prepare(fromCatalog: excluded, sourceTypes: [:])
        XCTAssertEqual(excludedOutcome, .cannotAnswer("a song removed from this device is in the catalog"))
        XCTAssertTrue(LibrarySearchIndex.hasPendingPreparation)

        // 答得了:照常做完,删掉的那首没了,与装着时的相同。
        await loadedPreparation(loaded, songs: songs)
        let done = try await catalogPreparation(fromCatalog, library)
        guard case .recovered(_, let removed) = done else { return XCTFail("recovered: \(done)") }
        XCTAssertEqual(removed, 1)
        try await assertSameIndex(loaded, fromCatalog, songs: songs, "after the catalog could answer again")
        // 新索引对照从空开始拿同一份数组做的那份(行号从头连着排,与先建后删的那份不同)。
        let loadedFresh = makeIndex("\(prefix)-loaded-fresh", store: store)
        await loadedPreparation(loadedFresh, songs: songs)
        let freshOutcome = try await catalogPreparation(fresh, library)
        guard case .reconciled = freshOutcome else { return XCTFail("the fresh index: \(freshOutcome)") }
        try await assertSameIndex(loadedFresh, fresh, songs: songs, "the fresh index after the catalog could answer again")
        assertNoLoadAndNoArrayRead(library, since: before, "cannot answer")
    }

    /// 取消停在两页之间:标记照旧欠着,已经写下的那一页是对的;再来一次照常做完,与装着时的相同。
    func testACancelledCatalogPreparationStopsBetweenPagesAndStaysOwed() async throws {
        let prefix = "c3-cancel"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.searchFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let store = await assetStore(prefix, lyricSongID: "\(prefix)-filelyric")
        let loaded = makeIndex("\(prefix)-loaded", store: store)
        let songs = library.songs
        await loadedPreparation(loaded, songs: songs)
        let before = try await releaseWhenSettled(library, "release")

        let firstPage = expectation(description: "the first page is written")
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let pages = OSAllocatedUnfairLock(initialState: [Int]())
        let fromCatalog = makeIndex("\(prefix)-catalog", store: store, metadataBatch: { count in
            let first = pages.withLock { values in values.append(count); return values.count == 1 }
            if first {
                firstPage.fulfill()
                for await _ in gate.stream { break }
            }
        })
        LibrarySearchIndex.persistLibraryChangePending()
        let source = try XCTUnwrap(library.searchIndexCatalogSource())
        let preparation = Task { await fromCatalog.prepare(fromCatalog: source, sourceTypes: [:]) }
        await fulfillment(of: [firstPage], timeout: 30)
        preparation.cancel()
        gate.continuation.finish()
        let cancelled = await preparation.value
        XCTAssertEqual(cancelled, .cancelled)
        XCTAssertEqual(pages.withLock { $0 }, [LibrarySearchIndex.metadataBatchSize], "stopped after one page")
        XCTAssertTrue(LibrarySearchIndex.hasPendingPreparation, "still owed")
        let partial = try await fromCatalog.contentsForTesting().filter { $0.hasPrefix("metadataSearchState|") }
        XCTAssertEqual(partial.count, LibrarySearchIndex.metadataBatchSize)

        let finished = try await catalogPreparation(fromCatalog, library)
        guard case .reconciled = finished else { return XCTFail("finished: \(finished)") }
        XCTAssertFalse(LibrarySearchIndex.hasPendingPreparation)
        try await assertSameIndex(loaded, fromCatalog, songs: songs, "after a cancelled preparation was redone")
        assertNoLoadAndNoArrayRead(library, since: before, "cancelled and redone")
    }

    // MARK: Resumed, not restarted

    /// 同一个目录,只是在 `cancelling` 答「是」的那一刻把正在做准备的那个任务取消掉(场景回来、后台到期就是这样)。
    private func cancellingSource(
        _ base: LibrarySearchCatalogSource, cancelling: @escaping @Sendable () -> Bool
    ) -> LibrarySearchCatalogSource {
        LibrarySearchCatalogSource(
            catalog: {
                if cancelling() { withUnsafeCurrentTask { $0?.cancel() } }
                return base.catalog()
            },
            acknowledgeWrites: base.acknowledgeWrites, isExcluded: base.isExcluded
        )
    }

    /// 删行那一步(索引的每一行问一遍在不在目录里)被取消之后从停下的那一段接着看;看完了、一页还没翻就被取消,不再重看。
    /// 从前两种情形下次都从第一行重看:几十万首的库在后台给的几十秒里看不完,每次进后台都白读一遍。
    func testACancelledRemovalCheckContinuesWhereItStopped() async throws {
        let prefix = "c3-prune"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.searchFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let store = await assetStore(prefix, lyricSongID: "\(prefix)-filelyric")
        let songs = library.songs
        // 索引里多出来的旧行(目录里没有的歌),排在最后,有的带歌词。
        let stale = (0..<20).map { index in
            Song(id: "\(prefix)-stale-\(index)", title: "Stale Track \(index)", albumTitle: "Stale Album", artistName: "Stale Artist",
                 duration: 180, fileFormat: .flac, filePath: "/Music/Stale/\(index).flac", sourceID: Self.sourceA,
                 lyricsText: index % 2 == 0 ? "stale line \(index)" : nil)
        }
        let loaded = makeIndex("\(prefix)-loaded", store: store)
        let fromCatalog = makeIndex("\(prefix)-catalog", store: store)
        for index in [loaded, fromCatalog] { await loadedPreparation(index, songs: songs + stale) }
        LibrarySearchIndex.maintenanceDefaults.removeObject(forKey: LibrarySearchIndex.reportedPathsPreparedKey)
        await loadedPreparation(loaded, songs: songs)
        let before = try await releaseWhenSettled(library, "release")
        let base = try XCTUnwrap(library.searchIndexCatalogSource())
        let contents = try await fromCatalog.contentsForTesting()
        let total = contents.filter {
            $0.hasPrefix("metadataSearchState|") || $0.hasPrefix("lyricsSearchDocuments|")
        }.count
        XCTAssertGreaterThan(total, songs.count + stale.count)

        let step = 128
        LibrarySearchIndex.catalogStepRowsForTesting = step
        // 流水那条不走:删行那一步在整库对账的最前面。
        LibrarySearchIndex.maintenanceDefaults.removeObject(forKey: LibrarySearchIndex.reportedPathsPreparedKey)
        LibrarySearchIndex.persistLibraryChangePending()

        /// 做一次准备,看到 `limit` 行索引之后取消;返回结果与这一次看过的行数。
        func attempt(cancelAfter limit: Int) async -> (outcome: LibrarySearchIndex.CatalogPreparationOutcome, checked: Int) {
            LibrarySearchIndex.catalogCheckedRowsForTesting = 0
            let cancelling = cancellingSource(base) { LibrarySearchIndex.catalogCheckedRowsForTesting >= limit }
            let task = Task { await fromCatalog.prepare(fromCatalog: cancelling, sourceTypes: [:]) }
            let outcome = await task.value
            return (outcome, LibrarySearchIndex.catalogCheckedRowsForTesting)
        }

        let first = await attempt(cancelAfter: total / 2)
        XCTAssertEqual(first.outcome, .cancelled)
        XCTAssertLessThan(first.checked, total)
        let second = await attempt(cancelAfter: total - first.checked)
        XCTAssertEqual(second.outcome, .cancelled)
        XCTAssertTrue(LibrarySearchIndex.hasPendingPreparation, "still owed")
        let third = await attempt(cancelAfter: .max)
        guard case .reconciled(let count, _) = third.outcome else { return XCTFail("finished: \(third.outcome)") }
        XCTAssertEqual(count, songs.count)
        XCTAssertLessThanOrEqual(third.checked, 2 * step, "only the steps that were not finished are looked at again")
        XCTAssertLessThanOrEqual(first.checked + second.checked + third.checked, total + 2 * step)
        XCTAssertFalse(LibrarySearchIndex.hasPendingPreparation)
        try await assertSameIndex(loaded, fromCatalog, songs: songs, "after two cancelled removal checks")
        assertNoLoadAndNoArrayRead(library, since: before, "cancelled and resumed")
    }

    /// 清掉大批已经不在库里的旧行时,歇的只按干活的时间算。从前把批与批之间歇着的时间也当成干活,每一段再多歇四倍,
    /// 清得慢四五倍:索引要进出后台好多次才算完,这期间每搜一次歌词都得把全库的歌词逐首读一遍。
    func testRemovingManyStaleRowsRestsOnlyForTheWorkItDid() async throws {
        let prefix = "c3-rests"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let index = makeIndex("\(prefix)-catalog", store: MetadataAssetStore(
            storageDirectory: directory.appendingPathComponent("\(prefix)-assets", isDirectory: true)
        ))
        let stale = (0..<(6 * LibrarySearchIndex.metadataBatchSize)).map { number in
            Song(id: "\(prefix)-stale-\(number)", title: "Stale Track \(number)", albumTitle: "Stale Album", artistName: "Stale Artist",
                 duration: 180, fileFormat: .flac, filePath: "/Music/Stale/\(number).flac", sourceID: Self.sourceA)
        }
        await loadedPreparation(index, songs: library.songs + stale)
        _ = try await releaseWhenSettled(library, "release")
        // 流水那条不走:删行那一步在整库对账的最前面。
        LibrarySearchIndex.maintenanceDefaults.removeObject(forKey: LibrarySearchIndex.reportedPathsPreparedKey)

        func idleRatio() -> Double {
            SearchIndexWorkPacing.delay(
                workSeconds: 0.01, thermalLevel: ProcessInfo.processInfo.thermalState.rawValue,
                isLowPower: ProcessInfo.processInfo.isLowPowerModeEnabled
            ) / 0.01
        }
        let ratioBefore = idleRatio()
        let rests = OSAllocatedUnfairLock(initialState: [TimeInterval]())
        let started = ProcessInfo.processInfo.systemUptime
        let outcome = try await LibrarySearchIndex.$restObserverForTesting.withValue({ seconds in
            rests.withLock { $0.append(seconds) }
        }, operation: {
            try await catalogPreparation(index, library)
        })
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        guard case .reconciled(_, let removed) = outcome else { return XCTFail("finished: \(outcome)") }
        XCTAssertEqual(removed, stale.count)
        let taken = rests.withLock { $0 }
        XCTAssertGreaterThanOrEqual(taken.count, 6, "one rest after every batch")
        let rested = taken.reduce(0, +)
        XCTAssertGreaterThan(rested, 0)
        // 不歇的那部分时间全算成干活,歇的也不该超过它的这么多倍。
        XCTAssertLessThanOrEqual(rested, max(ratioBefore, idleRatio()) * (elapsed - rested), "a rest is not work")
    }

    /// 按流水补到半路被取消:补过的那几段位置已经记下,下次只补剩下的。从前改过的歌要一次补完才记位置,
    /// 超过上限就整库对账,被取消一次就从头再来一遍。
    func testACancelledChangeFeedRecoveryKeepsTheStepsItFinished() async throws {
        let prefix = "c3-feed-steps"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.searchFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let store = await assetStore(prefix, lyricSongID: "\(prefix)-filelyric")
        let cancelsAfterRows = OSAllocatedUnfairLock(initialState: Int.max)
        let fromCatalog = makeIndex("\(prefix)-catalog", store: store, metadataBatch: { count in
            let cancels = cancelsAfterRows.withLock { remaining -> Bool in
                guard remaining != .max else { return false }
                remaining -= count
                return remaining <= 0
            }
            if cancels { withUnsafeCurrentTask { $0?.cancel() } }
        })
        let loaded = makeIndex("\(prefix)-loaded", store: store)
        await loadedPreparation(loaded, songs: library.songs)
        _ = try await releaseWhenSettled(library, "first release")
        guard case .reconciled = try await catalogPreparation(fromCatalog, library) else { return XCTFail("the first preparation") }
        let recorded = try await fromCatalog.storedCatalogCursorForTesting()
        let start = try XCTUnwrap(recorded)

        let edited = library.songs.prefix(700).map { song in
            var changed = song
            changed.title = "\(song.title) (edited)"
            return changed
        }
        library.replaceSongs(edited)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("persisted the edits") }
        await assertShadowMatches(library, "after the edits")
        let songs = library.songs
        await loadedPreparation(loaded, songs: songs)
        let before = try await releaseWhenSettled(library, "second release")

        LibrarySearchIndex.catalogStepRowsForTesting = 100
        cancelsAfterRows.withLock { $0 = 350 }
        LibrarySearchIndex.persistLibraryChangePending()
        let base = try XCTUnwrap(library.searchIndexCatalogSource())
        let preparation = Task { await fromCatalog.prepare(fromCatalog: base, sourceTypes: [:]) }
        let cancelled = await preparation.value
        XCTAssertEqual(cancelled, .cancelled)
        XCTAssertTrue(LibrarySearchIndex.hasPendingPreparation, "still owed")
        let stopped = try await fromCatalog.storedCatalogCursorForTesting()
        let reached = try XCTUnwrap(stopped)
        XCTAssertEqual(reached.epoch, start.epoch)
        XCTAssertGreaterThan(reached.seq, start.seq, "the finished steps are recorded")

        cancelsAfterRows.withLock { $0 = .max }
        let finished = try await catalogPreparation(fromCatalog, library)
        guard case .recovered(let changed, _) = finished else { return XCTFail("the change feed answers: \(finished)") }
        XCTAssertLessThanOrEqual(changed, edited.count - 200, "only the rest is applied")
        XCTAssertFalse(LibrarySearchIndex.hasPendingPreparation)
        try await assertSameIndex(loaded, fromCatalog, songs: songs, "after a cancelled change-feed recovery")
        assertNoLoadAndNoArrayRead(library, since: before, "cancelled and resumed")
    }
}
