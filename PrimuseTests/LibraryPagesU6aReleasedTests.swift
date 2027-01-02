import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 6c 单元 4 U6a:流派页与流派详情、环境音页、重复歌曲页的查找、智能歌单(规则歌单)在歌曲模型放掉之后从曲库目录
/// 作答,与模型在内存里时相同;答的时候不装模型、不读整库数组。
@MainActor
final class LibraryPagesU6aReleasedTests: LibraryReleasedTwinTestCase {
    /// 夹具之外加两首「同一首歌的另一份文件」(同名、同艺人、同时长,不同路径与格式),让重复歌曲页有东西找。
    static func duplicates(prefix: String) -> [Song] {
        (1...2).map { copy in
            var song = Song(
                id: "\(prefix)-blue-1-copy-\(copy)", title: "Blue 1", albumTitle: "Blue Room", artistName: "Ada",
                albumArtistName: "Ada", trackNumber: 1, discNumber: 1, duration: 180, fileFormat: copy == 1 ? .mp3 : .m4a,
                filePath: "/Copies/\(copy)/Blue 1.\(copy == 1 ? "mp3" : "m4a")", sourceID: sourceA, genre: "Pop", year: 2001
            )
            song.dateAdded = Date(timeIntervalSince1970: 1_700_100_000 + Double(copy))
            return song
        }
    }

    func testGenresAndGenreDetailAnswerFromTheCatalogWhileReleased() async throws {
        let prefix = "u6a-genres"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        func picture(_ genres: [LibraryGenre]) -> [String] {
            genres.map { "\($0.id)|\($0.name)|\($0.songCount)|\($0.albumCount)|\($0.representativeSongIDs)" }.sorted()
        }
        let genresLoaded = picture(library.visibleGenres)
        XCTAssertGreaterThan(genresLoaded.count, 1)
        func detail(_ genres: [LibraryGenre]) async throws -> [String] {
            var lines: [String] = []
            for genre in genres {
                let read = await library.genreContentsOffTheMain(genre.id)
                let contents = try XCTUnwrap(read, genre.id)
                XCTAssertEqual(contents.songIDs.count, genre.songCount, "\(genre.id): the counts shown until the songs arrive")
                XCTAssertEqual(contents.albums.count, genre.albumCount, "\(genre.id): the counts shown until the songs arrive")
                lines.append("\(genre.id) songs=\(contents.songIDs) albums=\(contents.albums.map(\.id))")
            }
            return lines.sorted()
        }
        let detailLoaded = library.visibleGenres.map { genre in
            "\(genre.id) songs=\(library.songs(forGenre: genre.id).map(\.id)) albums=\(Self.pageOrder(library.albums(forGenre: genre.id)))"
        }.sorted()

        let before = try await releaseForReal(library)
        let host = try XCTUnwrap(library.catalogHost)
        let list = GenreCatalogList()
        list.activate(host: host)
        defer { list.deactivate() }
        let deadline = ContinuousClock.now + .seconds(5)
        while list.readableGenres == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let genres = try XCTUnwrap(list.readableGenres, "the page's catalog list arrives while released")
        XCTAssertEqual(picture(genres), genresLoaded, "the same genres, counts and card covers")
        let detailReleased = try await detail(genres)
        XCTAssertEqual(detailReleased, detailLoaded, "the genre pages' songs and albums")
        assertNoLoadAndNoArrayRead(library, since: before, "genres while released")
    }

    /// 播放页歌名下面那一行点开的流派(#732),和从流派列表点进去的是同一个:id、名字、数量、代表歌曲都一样。
    func testGenresOpenedFromThePlayerAreTheOnesInTheList() async throws {
        let prefix = "u6a-player-genre"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix))
        await library.waitForCatalogMirror()
        let listed = try await library.loadCatalogGenres()
        var opened = Set<String>()
        // 环境音、有声书不进流派页,播放页也不给它们显示这一行。
        for song in library.musicSongs {
            for genre in PlayerYearGenreLine(song: song).genres where opened.insert(genre.id).inserted {
                let target = await library.genreForOpening(genre, waitingAtMost: 30)
                XCTAssertEqual(target, listed.first { $0.id == genre.id }, genre.name)
                XCTAssertEqual(LibraryDeepLink.genre(target).landingSection, .genres)
            }
        }
        XCTAssertEqual(opened, Set(listed.map(\.id)))
        let gone = LibraryGenre(id: "no-such-genre", name: "Gone", songCount: 0, albumCount: 0, representativeSongIDs: [])
        let reopened = await library.genreForOpening(gone)
        XCTAssertEqual(reopened, gone)
    }

    /// 流派页的专辑次序:新的年份在前,同年按标题。
    private static func pageOrder(_ albums: [Album]) -> [String] {
        albums.sorted { lhs, rhs in
            let years = (lhs.year ?? Int.min, rhs.year ?? Int.min)
            if years.0 != years.1 { return years.0 > years.1 }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }.map(\.id)
    }

    /// 流派页在主线程外读到的歌与专辑,跟从整库歌曲逐首挑出来的一样:库内顺序、停用源里的不在、本机移除的不在。
    func testGenrePageContentsMatchTheLibraryWithoutDisabledSourcesOrRemovedSongs() async throws {
        let prefix = "u6a-genre-page"
        func song(_ id: String, album: String?, year: Int?, source: String) -> Song {
            Song(id: "\(prefix)-\(id)", title: "Harbour \(id)", albumTitle: album, artistName: "Mira", albumArtistName: "Mira",
                 trackNumber: 1, duration: 200, fileFormat: .flac, filePath: "/Music/Mira/\(id).flac", sourceID: source,
                 genre: "Pop", year: year)
        }
        let more = [
            song("old", album: "Old Harbour", year: 1994, source: Self.sourceA),
            song("paper", album: "Paper Boats", year: 2019, source: Self.sourceA),
            song("ferry", album: "Night Ferry", year: 2019, source: Self.sourceA),
            song("undated", album: "No Date", year: nil, source: Self.sourceA),
            song("single", album: nil, year: 2020, source: Self.sourceA),
            song("hidden", album: "Hidden Tides", year: 2024, source: Self.sourceB),
        ]
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: more)
        await library.waitForCatalogMirror()
        let genreID = try XCTUnwrap(library.visibleGenres.first { $0.name == "Pop" }?.id)

        func check(_ step: String) async throws -> GenreContents {
            // 夹具里的「Rock/Pop」是另一个流派:按斜杠拆开要自己打开,默认不拆。
            let expected = library.visibleSongs.filter { $0.genre == "Pop" }
            let albumIDs = Set(expected.compactMap(\.albumID))
            let read = await library.genreContentsOffTheMain(genreID)
            let contents = try XCTUnwrap(read, step)
            XCTAssertEqual(contents.songIDs, expected.map(\.id), "\(step): songs")
            XCTAssertEqual(contents.albums.map(\.id), Self.pageOrder(library.visibleAlbums.filter { albumIDs.contains($0.id) }),
                           "\(step): albums")
            return contents
        }
        let all = try await check("everything")
        XCTAssertTrue(all.songIDs.contains("\(prefix)-ferry"))
        XCTAssertFalse(all.songIDs.contains { $0.hasSuffix("-hidden") || $0.contains("-blueb-") }, "the disabled source stays hidden")
        let titles = all.albums.map(\.title)
        XCTAssertEqual(Array(titles.prefix(2)), ["Night Ferry", "Paper Boats"])
        XCTAssertEqual(Array(titles.suffix(2)), ["Old Harbour", "No Date"])

        _ = try library.removeSongsFromThisDevice([try XCTUnwrap(library.storedSong(id: "\(prefix)-ferry"))])
        XCTAssertFalse(library.deviceLocalExcludedSongIdentities.isEmpty)
        await library.waitForCatalogMirror()
        let remaining = try await check("after removing a song from this device")
        XCTAssertEqual(remaining.songIDs, all.songIDs.filter { $0 != "\(prefix)-ferry" })

        let unknown = await library.genreContentsOffTheMain("no-such-genre")
        XCTAssertEqual(unknown?.songIDs, [], "an empty genre is an answer, not a failed read")
        XCTAssertEqual(unknown?.albums.count, 0)
    }

    /// 一次还没答的读:页面在等,由用例决定什么时候答、答什么(nil:没读出来)。
    @MainActor
    private final class HeldReads {
        private var waiting: [CheckedContinuation<[String]?, Never>] = []
        private(set) var started = 0
        var held: Int { waiting.count }

        func read() async -> [String]? {
            started += 1
            return await withCheckedContinuation { waiting.append($0) }
        }

        func answer(_ value: [String]?) {
            waiting.removeFirst().resume(returning: value)
        }
    }

    /// 目录答得晚、第一次没答出来:一直是「还没读到」,自己再读,读到的空才是真的空;目录又变时旧内容留着,正在读的
    /// 不被打断;离开页面就停,回来接着读。
    func testAPageKeepsAskingUntilAnsweredAndKeepsItsContentWhileReadingAgain() async throws {
        let prefix = "u6a-page"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix))
        await library.waitForCatalogMirror()
        let reads = HeldReads()
        let page = CatalogPageContent<[String]>(retryDelay: { _, _ in .milliseconds(20) })
        func latest() -> CatalogPageKey { CatalogPageKey("pop", library: library) }
        func open() -> Task<Void, Never> {
            let key = page.taskKey(latest())
            return Task { await page.load(key, latest: latest) { await reads.read() } }
        }
        func settle(_ step: String, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(condition(), step)
        }
        func change(_ index: Int) async {
            library.addSongs([Song(id: "\(prefix)-new-\(index)", title: "Lantern \(index)", albumTitle: "Lanterns", artistName: "Mira",
                                   trackNumber: index, duration: 200, fileFormat: .flac, filePath: "/Music/Lanterns/\(index).flac",
                                   sourceID: Self.sourceA, genre: "Pop")], affectedSourceIDs: [Self.sourceA])
            await library.waitForCatalogMirror()
        }

        let opened = latest()
        let first = open()
        try await settle("the first read starts") { reads.held == 1 }
        XCTAssertNil(page.value(for: "pop"), "not read yet is not empty")
        await change(1)
        XCTAssertNotEqual(latest(), opened)
        XCTAssertEqual(page.taskKey(latest()), opened, "a commit does not restart the read that is running")

        reads.answer(nil)
        try await settle("it asks again by itself") { reads.held == 1 && reads.started == 2 }
        XCTAssertNil(page.value(for: "pop"), "a failed read is not an empty genre")
        reads.answer([])
        await first.value
        XCTAssertEqual(page.value(for: "pop"), [], "an empty answer is an answer")
        XCTAssertNil(page.value(for: "rock"), "never the content of another page")
        XCTAssertEqual(page.loadedKey, latest(), "the retry read the current catalogue")
        XCTAssertEqual(page.taskKey(latest()), latest())
        await open().value
        XCTAssertEqual(reads.started, 2, "coming back to the same catalogue reads nothing")

        await change(2)
        let second = open()
        try await settle("the changed catalogue is read") { reads.held == 1 }
        XCTAssertEqual(page.value(for: "pop"), [], "the content stays while a newer version is read")
        reads.answer(["a"])
        await second.value
        XCTAssertEqual(page.value(for: "pop"), ["a"])

        await change(3)
        let left = open()
        try await settle("reading before leaving") { reads.held == 1 }
        left.cancel()
        let returned = open()
        try await settle("coming back reads again") { reads.held == 2 }
        let reading = page.taskKey(latest())
        await change(4)
        reads.answer(["late"])
        await left.value
        XCTAssertEqual(page.value(for: "pop"), ["a"], "the page that went away does not store its answer")
        XCTAssertEqual(page.taskKey(latest()), reading, "nor does it disturb the read of the page that came back")
        reads.answer(["b"])
        await returned.value
        XCTAssertEqual(page.value(for: "pop"), ["b"])
        XCTAssertEqual(page.taskKey(latest()), latest(), "the change made meanwhile is still to be read")
        XCTAssertNotEqual(page.loadedKey, latest())
        XCTAssertEqual(reads.held, 0)
    }

    /// 目录说可读、这一次却没读出来(计数、流派):隔一会儿自己再读,不等下一次目录变化 —— 曲库不再变的话那一下不会来,
    /// 资料库入口与流派页就一直停在占位上。离开流派页再回来也从头读。
    func testCountsAndGenresThatCouldNotBeReadAreReadAgainWithoutACatalogChange() async throws {
        let prefix = "u6a-retry"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let host = try XCTUnwrap(library.catalogHost)
        func settle(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        }
        // 镜像给不出目录,修订号却已经说可读:这时的读都抛「答不了」。
        host.mirror.setReadable(false)
        defer { host.mirror.setReadable(true) }
        try await settle { !host.revisions.isReadable }
        host.revisions.setReadable(true)
        XCTAssertTrue(host.revisions.isReadable)
        XCTAssertNil(host.mirror.readableCatalog)

        let counts = LibraryCountsModel(host: host)
        let left = GenreCatalogList()
        left.activate(host: host)
        let genres = GenreCatalogList()
        genres.activate(host: host)
        defer { genres.deactivate() }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(counts.counts, "not counted is not zero")
        XCTAssertNil(genres.genres)
        left.deactivate()

        host.mirror.setReadable(true)
        try await settle { counts.counts != nil && genres.genres != nil }
        XCTAssertEqual(counts.counts?.visibleSongCount, library.visibleSongs.count)
        XCTAssertFalse(try XCTUnwrap(genres.genres).isEmpty)

        XCTAssertNil(left.genres, "a page that went away stops reading")
        left.activate(host: host)
        defer { left.deactivate() }
        try await settle { left.genres != nil }
        XCTAssertEqual(left.genres, genres.genres, "and reads again when it comes back")
    }

    func testAmbientSoundsAnswerFromTheCatalogWhileReleased() async throws {
        let prefix = "u6a-ambient"
        let rain = (1...3).map { index in
            Song(id: "\(prefix)-sound-\(index)", title: "Sound \(index)", albumTitle: "Sleep", artistName: "Nature",
                 trackNumber: index, duration: 600, fileFormat: .flac, filePath: "/Ambient/sound-\(index).flac",
                 sourceID: Self.sourceA, genre: "White Noise")
        }
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix) + rain)
        await assertShadowMatches(library, "fixture")
        let loaded = library.ambientSongs.map(\.id)
        XCTAssertGreaterThan(loaded.count, 1)

        let before = try await releaseForReal(library)
        let reader = try XCTUnwrap(library.readableCatalogReader)
        let released = try await AmbientSoundBoard.catalogAmbientSongs(reader).map(\.id)
        XCTAssertEqual(released, loaded, "the same sounds in library order")
        assertNoLoadAndNoArrayRead(library, since: before, "ambient sounds while released")
    }

    func testDuplicateScanAnswersFromTheCatalogWhileReleased() async throws {
        let prefix = "u6a-duplicates"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix) + Self.duplicates(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        func picture(_ groups: [DuplicateGroup]) -> [String] {
            groups.map { "\($0.id)|\($0.title)|\($0.songs.map(\.id))" }.sorted()
        }
        let loaded = picture(DuplicateDetector.detect(in: library.visibleSongs))
        XCTAssertFalse(loaded.isEmpty, "the fixture has a duplicate group")

        let before = try await releaseForReal(library)
        let reader = try XCTUnwrap(library.readableCatalogReader)
        let released = picture(try await DuplicateCatalogScan.detect(reader: reader))
        XCTAssertEqual(released, loaded, "the same groups, best copy first")
        assertNoLoadAndNoArrayRead(library, since: before, "duplicate scan while released")
    }

    /// 规则歌单(任何规则字段都在目录上逐首照同一份编译好的规则算,见双写测试里的 150 步随机比对)放掉之后照样从目录
    /// 作答;AI 歌单按身份对回要整库数组,详情页那时替自己占用(`matchToken` 是 `.uncached`)。
    func testRulePlaylistsMatchOnTheCatalogWhileReleased() async throws {
        let prefix = "u6a-smart"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let smart = SmartPlaylist(
            id: "\(prefix)-ada", name: "Ada",
            ruleGroups: [SmartPlaylistRuleGroup(
                rules: [SmartPlaylistRule(field: .artistName, op: .contains, value: "Ada")], combinator: .and, isExcluded: false
            )],
            groupCombinator: .and, limit: nil, sortField: .title, sortDirection: .ascending
        )
        let history = PlayHistoryStore.shared
        let loaded = SmartPlaylistEngine.match(smart, in: library, history: history).map(\.id)
        XCTAssertFalse(loaded.isEmpty)

        let before = try await releaseForReal(library)
        guard case .catalog = SmartPlaylistEngine.matchToken(for: smart, in: library, history: history) else {
            return XCTFail("a rule playlist matches on the catalog while released")
        }
        let released = await SmartPlaylistEngine.matchedSongIDs(smart, in: library, history: history)
        XCTAssertEqual(released, loaded, "the same songs in the same order")
        assertNoLoadAndNoArrayRead(library, since: before, "rule playlist while released")
    }
}
