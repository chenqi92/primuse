import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// S7b:标题、专辑、艺人、专辑艺人(以及推断要看的年份、碟号、曲号)变了的整行替换,在歌曲模型不在内存里时按 id 落地,
/// 与模型一直在内存里的库逐项相同。S7a 的三个库(一直装着 / 装好后真放掉 / 从没装过,从同一份落了盘的目录启动)上做同样的
/// 替换(`replaceSong`、`replaceSongs`、`replaceSongsPreparedOffMain`,同调用方那样先读出行再改),每一步之后比:交给旧库
/// 与目录的改动 —— 替换那一次,加上装着的库随后整库重新分组写回的专辑 id 纠正(没装的两个在同一份读里算好紧接着写)——、
/// 改名(喜欢跟过去)、手改记录、封面失效与其它通知、替换令牌、按源计数;没装的两个不排队、不占用、不装、不读整库数组。
/// 全部做完比目录(连同行上存的专辑 / 艺人 id);再装回来比一切(歌曲每个字段、专辑艺人、小状态、整库快照、旧库、目录、深度影子)。
@MainActor
final class RegroupedRowsWithoutTheModelTests: IncomingRowsTwinTestCase {
    override func setUp() async throws {
        try await super.setUp()
        MusicLibrary.regroupedRowsRefusalsForTesting = []
    }

    override func tearDown() async throws {
        MusicLibrary.regroupInFlightBoundForTesting = nil
        MusicLibrary.regroupedRowsRefusalsForTesting = nil
        try await super.tearDown()
    }

    /// 样例库加:一张合唱折进独唱的专辑(同目录同年份,没有专辑艺人)、两首各自独占艺人与专辑的歌、一张没有专辑艺人的
    /// 合辑(三位艺人各自一张)和同目录里一首光秃的行。
    private func regroupFixture(_ prefix: String) -> [Song] {
        var songs = Self.fixture(prefix: prefix)
        var kim = Self.row("\(prefix)-duo-1", "Duo 1", album: "Duo", artist: "Kim", path: "/Music/Duo/1.flac")
        kim.year = 2010
        var duet = Self.row("\(prefix)-duo-2", "Duo 2", album: "Duo", artist: "Kim & Lee", path: "/Music/Duo/2.flac")
        duet.year = 2010
        duet.trackNumber = 2
        songs += [kim, duet]
        songs.append(Self.row("\(prefix)-solo", "Solo", album: "Alone", artist: "Ola", path: "/Music/Ola/Alone/1.flac"))
        songs.append(Self.row("\(prefix)-lone", "Lone", album: "Lonely", artist: "Pia", path: "/Music/Pia/Lonely/1.flac"))
        for track in 1...3 {
            var hit = Self.row("\(prefix)-hits-\(track)", "Hit \(track)", album: "Hits", artist: "Pop \(track)", path: "/Music/Hits/\(track).flac")
            hit.trackNumber = track
            songs.append(hit)
        }
        songs.append(Self.row("\(prefix)-hits-4", "Track 04", album: nil, artist: nil, path: "/Music/Hits/4.flac"))
        return songs
    }

    /// 一次替换看得见的结果(S7a 的那些,加上改名、手改记录、封面失效、单首替换的那一行)。
    struct RegroupLanding {
        var base = Landing()
        var renames: [String] = []
        var edits: [String] = []
        var artwork: [String] = []
        var replacedSong: Song?
    }

    /// 交给三个库的一步:回调里像调用方那样从这个库读出行、改好、交回去。装着的库随后的整库重新分组(纠正专辑 id 写回旧库)
    /// 也算进这一步(等它落定),没装的两个在同一次替换里就写了。
    func landRegroup(_ library: MusicLibrary, _ work: (MusicLibrary) async throws -> Void) async throws -> RegroupLanding {
        var renames: [String] = []
        var edits: [String] = []
        library.collectionRenameHandler = { batch in
            renames += batch.map { "\($0.kind.rawValue) '\($0.fromTitle)'/'\($0.fromArtist)' → '\($0.toTitle)'/'\($0.toArtist)'" }
        }
        library.userMetadataEditHandler = { transitions in
            edits += transitions.map { "\($0.updated.id) \($0.previous.userMetadataEditedAt != nil)→\($0.updated.userMetadataEditedAt != nil) \($0.updated.title)" }
        }
        defer {
            library.collectionRenameHandler = nil
            library.userMetadataEditHandler = nil
        }
        let artwork = ArtworkNoteRecorder()
        let observer = NotificationCenter.default.addObserver(forName: .primuseArtworkDidInvalidate, object: nil, queue: nil) {
            artwork.record($0)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        await library.waitForPendingIndex()
        var landing = RegroupLanding()
        landing.base = try await land(library) {
            try await work(library)
            await library.waitForPendingIndex()
        }
        landing.renames = renames
        landing.edits = edits
        landing.artwork = artwork.notes
        landing.replacedSong = library.lastReplacedSong
        return landing
    }

    /// 替换那一次交的行按 id 排好比(模型在内存里时按集合的遍历顺序交,每个实例一个顺序);纠正那一次同样。
    func assertSameRegroupLanding(
        _ actual: RegroupLanding, _ expected: RegroupLanding, _ step: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        var sortedActual = actual.base
        var sortedExpected = expected.base
        for index in sortedActual.changeSets.indices { sortedActual.changeSets[index].upserts.sort { $0.id < $1.id } }
        for index in sortedExpected.changeSets.indices { sortedExpected.changeSets[index].upserts.sort { $0.id < $1.id } }
        assertSameLanding(sortedActual, sortedExpected, step, file: file, line: line)
        XCTAssertEqual(actual.renames, expected.renames, "\(step): renames followed by favourites", file: file, line: line)
        XCTAssertEqual(actual.edits, expected.edits, "\(step): user edits recorded", file: file, line: line)
        XCTAssertEqual(actual.artwork, expected.artwork, "\(step): artwork invalidations", file: file, line: line)
        assertSameSongs(actual.replacedSong.map { [$0] } ?? [], expected.replacedSong.map { [$0] } ?? [],
                        "\(step): the single replaced row", file: file, line: line)
    }

    func assertRegroupOutsideTheModel(_ trio: Trio, _ step: String, file: StaticString = #filePath, line: UInt = #line) {
        assertOutsideTheModel(trio, step, file: file, line: line)
        XCTAssertEqual(MusicLibrary.regroupedRowsRefusalsForTesting ?? [], [], "\(step): nothing refused", file: file, line: line)
    }

    /// 目录这一层的样子,连同每一行上存的专辑 / 艺人 id(没装模型时页面按 id 读到的就是它们)。
    func regroupCatalogPicture(_ library: MusicLibrary) async throws -> [String: [String]] {
        var picture = try await catalogPicture(library)
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)
        picture["grouping"] = try catalog.songs(ids: picture["songs"] ?? []).map { "\($0.id) \($0.albumID ?? "-") \($0.artistID ?? "-")" }
        return picture
    }

    func step(
        _ trio: Trio, _ name: String, file: StaticString = #filePath, line: UInt = #line,
        _ work: (MusicLibrary) async throws -> Void
    ) async throws -> RegroupLanding {
        var landings: [RegroupLanding] = []
        for library in trio.all { landings.append(try await landRegroup(library, work)) }
        assertSameRegroupLanding(landings[1], landings[0], "\(name) released", file: file, line: line)
        assertSameRegroupLanding(landings[2], landings[0], "\(name) never loaded", file: file, line: line)
        assertRegroupOutsideTheModel(trio, name, file: file, line: line)
        return landings[0]
    }

    /// 补读只补时长与歌词(分组输入没变,本来就不等模型)、改歌名、改艺人(新艺人、旧艺人空了,手改)、挪进已有专辑、
    /// 建新专辑、清空一张专辑、整张专辑换专辑艺人(改名)、一首标成合辑(兄弟行跟着推断、要纠正)、改年份(合唱不再折进
    /// 独唱,兄弟行纠正)、改碟号、用户改过的字段在补读那一批里留着。三个库每一步相同;没装的两个不排队不装;目录相同
    /// (连同存的专辑 id);装回来之后一切相同。
    func testRegroupingReplacementsWhileTheModelIsOutLandLikeTheLoadedLibrary() async throws {
        let songs = regroupFixture("s7g")
        let id = Dictionary(uniqueKeysWithValues: songs.map { ($0.id.replacingOccurrences(of: "s7g-", with: ""), $0.id) })
        let storage = try await fixtureDirectory("s7g", songs: songs) { library in
            _ = library.createPlaylist(name: "Mix", songIDs: [songs[0].id, songs[4].id])
            library.setLiked(songID: songs[5].id, isLiked: true, propagatesServerMutation: false)
            library.recordPlayback(of: songs[1].id)
        }
        let trio = try await launchTrio(storage, "s7g")
        func stored(_ library: MusicLibrary, _ key: String) throws -> Song { try XCTUnwrap(library.storedSong(id: XCTUnwrap(id[key]))) }

        let backfill = try await step(trio, "a backfill batch of durations and lyrics") { library in
            var first = try stored(library, "blue-1")
            first.duration = 201
            var second = try stored(library, "comp-2")
            second.lyricsText = "la la"
            await library.replaceSongsPreparedOffMain([first, second], maintenance: .deferred)
        }
        XCTAssertEqual(backfill.base.changeSets.count, 1)
        let retitle = try await step(trio, "a retitle") { library in
            var song = try stored(library, "blue-3")
            song.title = "Blue 3 (Live)"
            library.replaceSong(song)
        }
        XCTAssertEqual(retitle.base.changeSets.first?.upserts.first?.title, "Blue 3 (Live)")
        let artist = try await step(trio, "an artist change that creates an artist and empties one") { library in
            var song = try stored(library, "solo")
            song.artistName = "Storm"
            song.userMetadataEditedAt = Date(timeIntervalSince1970: 1_700_900_000)
            library.replaceSong(song)
        }
        XCTAssertTrue(artist.renames.contains { $0.hasPrefix("artist ") }, "the artist's only song moved: favourites follow (\(artist.renames))")
        XCTAssertEqual(artist.edits.count, 1)
        let moves = try await step(trio, "into an existing album, a new album, an emptied album (batch)") { library in
            var joining = try stored(library, "comp-1")
            joining.albumTitle = "Blue Room"
            joining.artistName = "Ada"
            joining.albumArtistName = "Ada"
            var fresh = try stored(library, "comp-2")
            fresh.albumTitle = "Fresh Album"
            var emptied = try stored(library, "lone")
            emptied.albumTitle = "Lonely Again"
            library.replaceSongs([joining, fresh, emptied])
        }
        XCTAssertTrue(moves.renames.contains { $0.contains("'Lonely'") }, "the emptied album's favourite follows: \(moves.renames)")
        let albumArtist = try await step(trio, "a whole album's album artist") { library in
            let rows = try (1...2).map { try stored(library, "cue-\($0)") }.map { song -> Song in
                var song = song
                song.albumArtistName = "DJ Crew"
                return song
            }
            library.replaceSongs(rows)
        }
        XCTAssertTrue(albumArtist.renames.contains { $0.hasPrefix("album ") }, "the whole album moved: \(albumArtist.renames)")
        let compilation = try await step(trio, "one track tagged as a compilation") { library in
            var song = try stored(library, "hits-1")
            song.albumArtistName = "Various Artists"
            library.replaceSong(song)
        }
        XCTAssertEqual(compilation.base.changeSets.count, 2, "the other two tracks follow the tag (corrected)")
        XCTAssertEqual(compilation.base.changeSets.last?.upserts.map(\.id).sorted(), [id["hits-2"]!, id["hits-3"]!])
        let backfilled = try await step(trio, "a bare row tagged by the backfill entry (per-song id, then corrected)") { library in
            var song = try stored(library, "hits-4")
            song.title = "Hit 4"
            song.albumTitle = "Hits"
            song.artistName = "Pop 4"
            song.trackNumber = 4
            await library.replaceSongsPreparedOffMain([song], maintenance: .deferred)
        }
        XCTAssertEqual(backfilled.base.changeSets.count, 2, "the per-song album id is corrected to the compilation's")
        let year = try await step(trio, "a year change that stops the duet folding into the solo album") { library in
            var song = try stored(library, "duo-1")
            song.year = 2011
            await library.replaceSongsPreparedOffMain([song], maintenance: .deferred)
        }
        XCTAssertEqual(year.base.changeSets.count, 2, "the duet's album id is corrected (\(year.base.changeSets.map { $0.upserts.map(\.id) }))")
        XCTAssertEqual(year.base.changeSets.last?.upserts.map(\.id), [id["duo-2"]!])
        _ = try await step(trio, "a disc change") { library in
            var song = try stored(library, "cue-2")
            song.discNumber = 2
            library.replaceSongs([song], maintenance: .deferred)
        }
        _ = try await step(trio, "a user-edited title kept by a later backfill batch") { library in
            var edited = try stored(library, "book-1")
            edited.title = "Prologue"
            edited.userMetadataEditedAt = Date(timeIntervalSince1970: 1_700_900_100)
            library.replaceSong(edited)
            var later = try stored(library, "book-1")
            XCTAssertEqual(later.title, "Prologue")
            later.duration = 999
            later.bitRate = 320
            await library.replaceSongsPreparedOffMain([later], maintenance: .deferred)
        }

        let allIDs = songs.map(\.id)
        for library in trio.outside {
            XCTAssertEqual(smallStatePicture(library, songIDs: allIDs), smallStatePicture(trio.loaded, songIDs: allIDs),
                           "small state while the model is out")
        }
        let expected = try await regroupCatalogPicture(trio.loaded)
        for library in trio.outside {
            let picture = try await regroupCatalogPicture(library)
            XCTAssertEqual(picture, expected, "the catalog while the model is out (with the stored album ids)")
        }
        assertRegroupOutsideTheModel(trio, "after the replacements")
        try await assertEverythingEqualAfterLoading(trio, songIDs: allIDs, "regroup")
    }

    /// 五百首光秃的行(补读之前)一批补上专辑与艺人:同步一批(按目录推断),再按补读的批量(64 首一批,逐首口径)给另外
    /// 五百首补上。三个库相同;没装的两个不排队不装。
    func testFiveHundredRegroupedRowsLandLikeTheLoadedLibrary() async throws {
        let base = Self.fixture(prefix: "s7h")
        let bare = (0..<1_000).map { n in
            Self.row("s7h-bare-\(n)", "Track \(n)", album: nil, artist: nil, path: "/Music/Bulk/\(n / 20)/\(n).flac")
        }
        let storage = try await fixtureDirectory("s7h", songs: base + bare)
        let trio = try await launchTrio(storage, "s7h")
        func tagged(_ library: MusicLibrary, _ range: Range<Int>) throws -> [Song] {
            try range.map { n in
                var song = try XCTUnwrap(library.storedSong(id: "s7h-bare-\(n)"))
                song.albumTitle = "Bulk \(n / 20)"
                song.artistName = n % 20 == 3 ? "Guest \(n / 20)" : "Band \(n / 100)"
                song.trackNumber = n % 20 + 1
                return song
            }
        }
        let synced = try await step(trio, "one batch of 500") { library in
            library.replaceSongs(try tagged(library, 0..<500), maintenance: .deferred)
        }
        XCTAssertEqual(synced.base.changeSets.first?.upserts.count, 500)
        for start in stride(from: 500, to: 1_000, by: 64) {
            _ = try await step(trio, "backfill batch at \(start)") { library in
                await library.replaceSongsPreparedOffMain(try tagged(library, start..<min(1_000, start + 64)), maintenance: .deferred)
            }
        }
        let expected = try await regroupCatalogPicture(trio.loaded)
        for library in trio.outside {
            let picture = try await regroupCatalogPicture(library)
            XCTAssertEqual(picture, expected, "the catalog while the model is out")
        }
        try await assertEverythingEqualAfterLoading(trio, songIDs: base.map(\.id), "bulk")
    }

    /// 模型不在内存里时歌单与最近播放的整遍核对,没有本机移除的歌时只按 id 问在不在(不按 id 解出整首):路上删掉的、目录里
    /// 已经删掉的成员去掉,在的留下 —— 与装着的库清掉的相同;没装的两个不排队、不装、不读整库数组。
    func testPlaylistCleanupWithoutTheModelAsksPresenceByIDLikeTheLoadedLibrary() async throws {
        let songs = regroupFixture("s7p")
        let storage = try await fixtureDirectory("s7p", songs: songs) { library in
            _ = library.createPlaylist(name: "All", songIDs: songs.prefix(10).map(\.id))
            for song in songs.prefix(4) { library.recordPlayback(of: song.id) }
        }
        let trio = try await launchTrio(storage, "s7p")
        // 一首先删掉并等目录写到,一首删掉之后马上核对(还在路上)。
        for library in trio.all { _ = library.deleteSongs([songs[2]]) }
        for library in trio.outside {
            let host = try XCTUnwrap(library.catalogHost)
            _ = await host.pendingWrites.waitUntilAcknowledged(through: host.pendingWrites.lastSequence, timeout: .seconds(20))
        }
        var pictures: [[String]] = []
        for library in trio.all {
            _ = library.deleteSongs([songs[5]])
            // 装着的库的可见缓存要等随后的整库重建才换(S7a 记下的那个先后),核对之前让它落定。
            if library.isReady { await library.waitForPendingIndex() }
            library.cleanPlaylistAndHistoryEntriesForTesting()
            pictures.append(smallStatePicture(library, songIDs: songs.map(\.id)))
        }
        XCTAssertEqual(pictures[1], pictures[0], "released: the same members and plays as loaded")
        XCTAssertEqual(pictures[2], pictures[0], "never loaded: the same members and plays as loaded")
        XCTAssertFalse(pictures[0].contains { $0.contains(songs[2].id) || $0.contains(songs[5].id) }, "\(pictures[0])")
        XCTAssertTrue(pictures[0].contains { $0.contains(songs[9].id) })
        XCTAssertNotNil(trio.released.presentSongIDsOutsideTheModel([songs[0].id]), "the id-only answer is used")
        assertRegroupOutsideTheModel(trio, "cleanup")
    }

    /// 路上(目录还没确认)的写多过上限时:补读那一批先等目录跟上再按 id 落地,同步的整行替换照旧排队、把模型装回来。
    /// 各自与一直装着的库相同。上限用测试开关调到 4;两次调用之间不让出主线程,前一次的写还在路上(旧库的写要先回到
    /// 主线程封批)。
    func testRegroupingWithManyWritesInFlightWaitsForTheCatalogOrQueues() async throws {
        let songs = regroupFixture("s7w")
        let storage = try await fixtureDirectory("s7w", songs: songs)
        let trio = try await launchTrio(storage, "s7w")
        MusicLibrary.regroupInFlightBoundForTesting = 4
        func tagged(_ library: MusicLibrary, _ indices: [Int], album: String) throws -> [Song] {
            try indices.map { index in
                var song = try XCTUnwrap(library.storedSong(id: songs[index].id))
                song.albumTitle = album
                return song
            }
        }
        // 第一批八首落下(路上八条),紧接着第二批:补读入口先等目录确认再落地。
        var landings: [RegroupLanding] = []
        for library in trio.all {
            landings.append(try await landRegroup(library) { library in
                let first = try tagged(library, Array(0..<8), album: "Wave One")
                let second = try tagged(library, Array(8..<12), album: "Wave Two")
                await library.replaceSongsPreparedOffMain(first, maintenance: .deferred)
                if !library.isReady { XCTAssertGreaterThan(library.catalogHost?.pendingWrites.pendingCount ?? 0, 4, "in flight") }
                await library.replaceSongsPreparedOffMain(second, maintenance: .deferred)
            })
        }
        assertSameRegroupLanding(landings[1], landings[0], "settled released")
        assertSameRegroupLanding(landings[2], landings[0], "settled never loaded")
        assertRegroupOutsideTheModel(trio, "settled")

        // 同步入口:路上多过上限时不读,照旧排队、装回模型后落地。
        let never = trio.neverLoaded
        await never.waitForPendingIndex()
        never.persistedSongChangeSetsForTesting = []
        await never.replaceSongsPreparedOffMain(try tagged(never, Array(12..<18), album: "Wave Three"), maintenance: .deferred)
        XCTAssertGreaterThan(try XCTUnwrap(never.catalogHost).pendingWrites.pendingCount, 4, "in flight")
        try never.replaceSongs(tagged(never, [1, 2, 3, 4, 5], album: "Wave Four"))
        XCTAssertEqual(never.deferredMutationCountForTesting, 1, "queued for the model")
        XCTAssertEqual(never.persistedSongChangeSetsForTesting?.count, 1, "only the backfill batch was written by id")
        XCTAssertTrue(MusicLibrary.regroupedRowsRefusalsForTesting?.contains { $0.hasPrefix("more writes in flight") } == true)
        try await waitUntilReady(never)
        XCTAssertTrue(never.isReady, "the queued replacement brought the model back")
        await trio.loaded.replaceSongsPreparedOffMain(try tagged(trio.loaded, Array(12..<18), album: "Wave Three"), maintenance: .deferred)
        try trio.loaded.replaceSongs(tagged(trio.loaded, [1, 2, 3, 4, 5], album: "Wave Four"))
        await never.waitForPendingIndex()
        await trio.loaded.waitForPendingIndex()
        assertSameSongs(never.songs, trio.loaded.songs, "queued and replayed like the loaded library")
    }

    /// 先后:装载进行中来的替换排队、装好后重放;一批按 id 写完紧接着开始的装载带上它;排着一个等模型的突变时之后来的替换
    /// 跟在后面排;目录答不了时照旧排队、把模型装回来,不按 id 盲写。各自落完与一直装着的库相同。
    func testRegroupingReplacementsQueueBehindALoadAQueuedMutationAndWhenTheCatalogCannotAnswer() async throws {
        var songs = regroupFixture("s7q")
        let kept = Self.row("s7q-kept", "Kept", album: "Shelf", artist: "Keeper", path: "/Music/Keeper/kept.flac", size: 500)
        songs.append(kept)
        let storage = try await fixtureDirectory("s7q", songs: songs) { library in
            _ = try library.removeSongsFromThisDevice([kept])
        }
        let trio = try await launchTrio(storage, "s7q")
        func regroup(_ library: MusicLibrary, _ index: Int, album: String) throws {
            var song = try XCTUnwrap(library.storedSong(id: songs[index].id))
            song.albumTitle = album
            library.replaceSong(song)
        }

        // 1. 装载进行中:排队(不按 id 写),装好后重放。
        let released = trio.released
        let gate = IncomingLoadPauseGate()
        released.songModelLoadDidReadForTesting = { await gate.pause() }
        let load = Task { await released.holdSongModel(.userAction) }
        await gate.waitUntilStarted()
        XCTAssertTrue(released.isLoadingSongModelForTesting)
        released.persistedSongChangeSetsForTesting = []
        try regroup(released, 4, album: "During The Load")
        XCTAssertEqual(released.deferredMutationCountForTesting, 1, "the replacement waits for the running load")
        XCTAssertTrue((released.persistedSongChangeSetsForTesting ?? []).isEmpty, "nothing written by id meanwhile")
        await gate.release()
        let hold = await load.value
        released.songModelLoadDidReadForTesting = nil
        XCTAssertTrue(released.isReady)
        hold.end()
        try regroup(trio.loaded, 4, album: "During The Load")
        await released.waitForPendingIndex()
        await trio.loaded.waitForPendingIndex()
        assertSameSongs(released.songs, trio.loaded.songs, "replayed after the load")

        // 2. 按 id 写完紧接着开始装载:装载先等写入链,带上这一次。
        let never = trio.neverLoaded
        let neverBefore = never.songModelResidencyStatistics
        try regroup(never, 4, album: "During The Load")
        try regroup(never, 5, album: "Right Before The Load")
        XCTAssertEqual(never.deferredMutationCountForTesting, 0, "applied by id")
        assertNoLoadAndNoArrayRead(never, since: neverBefore, "the replacement")
        let neverHold = await never.holdSongModel(.userAction)
        neverHold.end()
        try regroup(trio.loaded, 5, album: "Right Before The Load")
        await never.waitForPendingIndex()
        await trio.loaded.waitForPendingIndex()
        assertSameSongs(never.songs, trio.loaded.songs, "the load carries the write made just before it")

        // 3. 排着一个等模型的突变(恢复「从本机移除」的歌):之后来的替换跟在后面排,一次装载,先后同装着的库。
        let queued = await launch(try copyOfDirectory(storage, "s7q-queued"), unloaded: true)
        try await waitUntilUsable(queued)
        guard !queued.isReady else { throw XCTSkip("the unloaded launch fell back to a full load (busy machine)") }
        let mirror = await launch(try copyOfDirectory(storage, "s7q-mirror"), unloaded: false)
        try await waitUntilReady(mirror)
        _ = try queued.restoreSongsRemovedFromThisDevice([kept.id])
        XCTAssertEqual(queued.deferredMutationCountForTesting, 1)
        try regroup(queued, 6, album: "Behind The Restore")
        XCTAssertEqual(queued.deferredMutationCountForTesting, 2, "the replacement queues behind the queued mutation")
        try await waitUntilReady(queued)
        _ = try mirror.restoreSongsRemovedFromThisDevice([kept.id])
        try regroup(mirror, 6, album: "Behind The Restore")
        await queued.waitForPendingIndex()
        await mirror.waitForPendingIndex()
        assertSameSongs(queued.songs, mirror.songs, "queued in order")

        // 4. 目录答不了(不再跟写):排队、请求装载,不按 id 写。
        let blind = await launch(try copyOfDirectory(storage, "s7q-blind"), unloaded: true)
        try await waitUntilUsable(blind)
        guard !blind.isReady else { throw XCTSkip("the unloaded launch fell back to a full load (busy machine)") }
        let blindBefore = blind.songModelResidencyStatistics
        let blindSong = try XCTUnwrap(blind.storedSong(id: songs[7].id))
        blind.catalogHost?.pendingWrites.suspend()
        blind.persistedSongChangeSetsForTesting = []
        var renamed = blindSong
        renamed.albumTitle = "Blind"
        blind.replaceSong(renamed)
        XCTAssertTrue((blind.persistedSongChangeSetsForTesting ?? []).isEmpty, "no blind write by id")
        XCTAssertEqual(blind.deferredMutationCountForTesting, 1, "queued for the model")
        try await waitUntilReady(blind)
        XCTAssertGreaterThan(blind.songModelResidencyStatistics.loads, blindBefore.loads)
        XCTAssertEqual(blind.storedSong(id: songs[7].id)?.albumTitle, "Blind", "applied after the load")
    }
}

/// 封面失效通知(按歌曲 id 与引用,一首的和一批的两种形状)。观察者不在主 actor 上:加锁存。
final class ArtworkNoteRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    func record(_ note: Notification) {
        let info = note.userInfo ?? [:]
        let line: String
        if let ids = info["songIDs"] as? [String] {
            line = "batch " + ids.sorted().joined(separator: ",") + " " + ((info["tokens"] as? [String]) ?? []).sorted().joined(separator: ",")
        } else {
            line = "song \(info["songID"] as? String ?? "?") \(info["oldRef"] as? String ?? "-") → \(info["newRef"] as? String ?? "-")"
        }
        lock.lock()
        recorded.append(line)
        lock.unlock()
    }

    var notes: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}
