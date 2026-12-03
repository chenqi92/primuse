import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// R1:相似歌曲、歌曲电台、每日推荐(首页「为你推荐」、主卡推荐、车机)在歌曲模型不在内存里时从曲库目录建的特征表上算,
/// 答案与装着模型时对同一份曲库算的逐首相同、先后相同、分数与理由相同 —— 不喜欢的歌、有声书与环境音、停用的源、
/// Apple Music 的行、播放记录(种子、常听的艺人、近一周 / 一月放过的)、冷启动、Last.fm 结果对回曲库都在里面。
/// 真放掉之后、从没装过模型的启动都一样;不占用、不装模型、不读整库数组。目录答不了时是「答不了」(nil),不是空列表。
@MainActor
final class MusicDiscoveryCatalogTests: LibraryReleasedTwinTestCase {
    /// 整秒:歌曲库落盘的加入时间只到秒(重新装回来的模型、曲库目录里都是整秒),比的是同一份曲库。
    private let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))

    override func setUp() async throws {
        try await super.setUp()
        // 进程里的两份特征表(内存里那份按修订号与条数认,目录那份按目录与修订号认)都从空开始。
        MusicDiscoveryEngine.releaseFeatureIndex()
        MusicDiscoveryCatalogTable.setRefusesForTesting(false)
        MusicDiscoveryCatalogTable.setNowForTesting(nil)
    }

    override func tearDown() async throws {
        MusicDiscoveryCatalogTable.setRefusesForTesting(false)
        MusicDiscoveryCatalogTable.setNowForTesting(nil)
        MusicDiscoveryEngine.releaseFeatureIndex()
        try await super.tearDown()
    }

    /// 够推荐挑的一份音乐(`count` 每个测试不同:内存里的特征表按音乐列表的修订号与条数认,两个新建的库会撞上)。
    /// 十位艺人(含只有空白、没有艺人、合唱、只差大小写的)、二十三张专辑(每九首一首没有专辑)、几种流派(含重音符号、
    /// 只有空白、多值)、年份与时长各异、一部分刚加进来、封面有无、有的带 id;另有六首 Apple Music。
    private func discoveryFixture(_ prefix: String, count: Int) -> [Song] {
        let genres: [String?] = ["Rock", "Jazz", "Pop", "Électro", nil, "  ", "Rock/Pop"]
        let artists: [String?] = ["Ada", "Ben", "Cleo", "Dan", "Émile", "Fay", nil, "  ", "Ada、Ben", "ada"]
        var songs = (0..<count).map { n -> Song in
            let artist = artists[n % artists.count]
            let album = n % 9 == 0 ? nil : "Album \(n % 23)"
            var song = Song(
                id: "\(prefix)-d\(n)", title: n % 13 == 0 ? "Same Title" : "Track \(n)", albumTitle: album,
                artistName: artist, trackNumber: n % 12 + 1, duration: n % 31 == 0 ? 0 : 150 + Double((n * 37) % 240),
                fileFormat: .flac, filePath: "Music/\(artist ?? "unknown")/\(album ?? "loose")/\(n).flac", sourceID: Self.sourceA
            )
            song.genre = genres[n % genres.count]
            song.year = n % 5 == 0 ? nil : 1980 + (n * 7) % 40
            song.dateAdded = now.addingTimeInterval(-Double((n * 7_919) % (60 * 86_400)))
            song.coverArtFileName = n % 4 == 0 ? nil : (n % 6 == 0 ? "" : "cover-\(n).jpg")
            if n % 17 == 0 { song.albumID = "album-id-\(n % 5)" }
            if n % 19 == 0 { song.artistID = "artist-id-\(n % 3)" }
            return song
        }
        let appleMusic = AppleMusicLibraryService.systemSourceID
        for n in 1...6 {
            var song = Song(
                id: "\(prefix)-am-\(n)", title: "AM \(n)", albumTitle: "AM Album", artistName: n.isMultiple(of: 2) ? "Ada" : "AM Artist",
                trackNumber: n, duration: 200 + Double(n), fileFormat: .aac, filePath: "\(prefix)-item-\(n)", sourceID: appleMusic
            )
            song.genre = "Pop"
            song.year = 2001
            song.dateAdded = now.addingTimeInterval(-Double(n) * 86_400)
            songs.append(song)
        }
        return songs
    }

    /// 播放记录:近一年、一月、一周各放过几首(种子、常听的艺人、近期放过的都从这里来)。
    private func history(_ songs: [Song], _ name: String) -> PlayHistoryStore {
        let history = PlayHistoryStore(storeURL: directory.appendingPathComponent("\(name)-history.json"))
        let plays: [(Int, Double)] = [(3, 2), (3, 30), (40, 5), (40, 200), (11, 1), (17, 9), (25, 0.5), (60, 100), (61, 3)]
        for (index, daysAgo) in plays where songs.indices.contains(index) {
            history.record(song: songs[index], startedAt: now.addingTimeInterval(-daysAgo * 86_400), listenedSec: 120)
        }
        return history
    }

    /// 一首不在曲库里的种子(别处来的、Apple Music 目录里的那种)。
    private func outsider(_ prefix: String, like song: Song) -> Song {
        var outsider = song
        outsider.id = "\(prefix)-outsider"
        outsider.artistName = "Somebody Else"
        outsider.filePath = "Elsewhere/outsider.flac"
        return outsider
    }

    private struct Picture {
        var similar: [[MusicDiscoveryResult]] = []
        var radio: [[MusicDiscoveryResult]] = []
        var daily: [[MusicDiscoveryResult]] = []
        var cold: [MusicDiscoveryResult] = []
        var hero: [[String]] = []
        var lastFm: [String] = []
    }

    private static let heroThemes: [HomeHeroRecommendationTheme] = [.daily, .catalogRewind, .recentCatalog]

    private func lastFmPass(_ songs: [Song]) -> SimilarTrackLibraryMatcher.Pass {
        SimilarTrackLibraryMatcher.Pass(
            tracks: [.init(title: songs[2].title, artist: "Cleo"), .init(title: "Same Title", artist: "Ada"),
                     .init(title: "AM 3", artist: "AM Artist"), .init(title: "Nothing Like It", artist: "Ben")],
            artists: ["Dan", "Émile", "Nobody"]
        )
    }

    private func lastFmPicture(_ result: SimilarTrackLibraryMatcher.Result, _ songs: [String: Song]) -> [String] {
        result.trackSongIDs.map { $0 ?? "-" } + result.artistSongIDs.map { $0.joined(separator: ",") }
            + songs.keys.sorted().map { "\($0)=\(songs[$0]?.title ?? "")" }
    }

    private func arrayRecommendationSnapshot(
        _ library: MusicLibrary, history: PlayHistoryStore = .shared, now: Date? = nil
    ) -> MusicDiscoveryEngine.RecommendationSnapshot {
        MusicDiscoveryEngine.RecommendationSnapshot(
            songs: library.musicSongs,
            recentSongs: library.recentlyPlayedSongs(limit: 12),
            historyEntries: history.musicEntries,
            now: now ?? self.now,
            libraryRevision: 1,
            excludedSongIDs: library.dislikedSongIDs
        )
    }

    private func arraySimilarSongs(
        to seed: Song, in library: MusicLibrary, history: PlayHistoryStore = .shared, limit: Int = 24
    ) throws -> [MusicDiscoveryResult] {
        let songs = library.musicSongs
        guard let index = try DiscoveryFeatureColumns(songs: songs)?.makeTable() else { return [] }
        let recentIDs = Set(history.entries(in: .month).map(\.songID))
        let ranked = MusicDiscoveryEngine.similarCandidates(
            to: seed, index: index, recentIDs: recentIDs, excluding: library.dislikedSongIDs, limit: max(limit * 4, 60)
        ).map { $0.result(in: songs) }
        return MusicDiscoveryEngine.mixed(seed: seed, sources: [ranked], limit: limit, limits: .similarList)
    }

    private func arraySongRadio(
        from seed: Song, in library: MusicLibrary, history: PlayHistoryStore = .shared, limit: Int = 48, now: Date
    ) throws -> [MusicDiscoveryResult] {
        guard seed.isPlayable else { return [] }
        let songs = library.musicSongs
        guard limit > 1, let index = try DiscoveryFeatureColumns(songs: songs)?.makeTable() else {
            return [MusicDiscoveryResult(song: seed, score: .greatestFiniteMagnitude, reasons: [.libraryPick])]
        }
        let recentMonthIDs = Set(history.entries(in: .month, now: now).map(\.songID))
        let fallbacks = MusicDiscoveryEngine.dailyRecommendations(
            from: arrayRecommendationSnapshot(library, history: history, now: now).makeInput(), limit: 24
        )
        let ranked = MusicDiscoveryEngine.radioCandidates(
            from: seed, index: index, recentMonthIDs: recentMonthIDs, excluding: library.dislikedSongIDs, limit: limit, now: now
        ).map { $0.result(in: songs) }
        return MusicDiscoveryEngine.radioQueue(
            seed: seed, ranked: ranked, fallbacks: fallbacks, excluding: library.dislikedSongIDs, limit: limit
        )
    }

    /// 内存数组路径的参照答案。
    private func loadedPicture(
        _ library: MusicLibrary, seeds: [Song], history: PlayHistoryStore, previous: Set<String>, lastFmSongs: [Song]
    ) async throws -> Picture {
        var picture = Picture()
        for seed in seeds {
            for limit in [8, 30] {
                picture.similar.append(try arraySimilarSongs(to: seed, in: library, history: history, limit: limit))
            }
            for limit in [20, 48] {
                picture.radio.append(try arraySongRadio(from: seed, in: library, history: history, limit: limit, now: now))
            }
        }
        let snapshot = arrayRecommendationSnapshot(library, history: history, now: now)
        for limit in [12, 24, HomeHeroRecommendationPolicy.rankedSongLimit] {
            picture.daily.append(MusicDiscoveryEngine.dailyRecommendations(from: snapshot.makeInput(), limit: limit))
        }
        let cold = MusicDiscoveryEngine.RecommendationSnapshot(
            songs: library.musicSongs, recentSongs: [], historyEntries: [], now: now, excludedSongIDs: library.dislikedSongIDs
        )
        picture.cold = MusicDiscoveryEngine.dailyRecommendations(from: cold.makeInput(), limit: 12)
        let ranked = picture.daily[2].map(\.song)
        for theme in Self.heroThemes {
            picture.hero.append(HomeHeroRecommendationPolicy.songCandidates(
                ranked: ranked, librarySongs: library.musicSongs, excludedSongIDs: library.dislikedSongIDs, theme: theme,
                minimumCount: 6, day: 20_261_128, round: 1, previous: previous
            ).map(\.id))
        }
        let pool = SimilarTrackLibrary.songs(library.musicSongs)
        let fed = try await pool.feeding(lastFmPass(lastFmSongs), excluding: library.dislikedSongIDs)
        let result = fed.result(songsPerArtist: 2)
        let matchedSongs = Dictionary(
            uniqueKeysWithValues: library.musicSongs
                .filter { Set(result.trackSongIDs.compactMap { $0 } + result.artistSongIDs.joined()).contains($0.id) }
                .map { ($0.id, $0) }
        )
        picture.lastFm = lastFmPicture(result, matchedSongs)
        return picture
    }

    /// 曲库目录建的特征表上算出的答案。答不了的一项记成 nil 的那一处 `XCTFail`。
    private func catalogPicture(
        _ library: MusicLibrary, seeds: [Song], history: PlayHistoryStore, previous: Set<String>, lastFmSongs: [Song],
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> Picture {
        var picture = Picture()
        func answered<T>(_ value: T?, _ what: String) -> T? {
            if value == nil { XCTFail("the catalog did not answer: \(what)", file: file, line: line) }
            return value
        }
        for seed in seeds {
            for limit in [8, 30] {
                let similar = await MusicDiscoveryEngine.similarSongsAnswer(
                    to: seed, in: library, history: history, limit: limit, fallback: .unanswered
                )
                picture.similar.append(answered(similar, "similar \(seed.id) \(limit)") ?? [])
            }
            for limit in [20, 48] {
                let radio = await MusicDiscoveryEngine.songRadioAnswer(
                    from: seed, in: library, history: history, limit: limit, now: now, fallback: .unanswered
                )
                picture.radio.append(answered(radio, "radio \(seed.id) \(limit)") ?? [])
            }
        }
        for limit in [12, 24, HomeHeroRecommendationPolicy.rankedSongLimit] {
            let daily = await MusicDiscoveryEngine.catalogDailyRecommendations(in: library, history: history, limit: limit, now: now)
            picture.daily.append(answered(daily, "daily \(limit)") ?? [])
        }
        let answering = await library.continuationCatalogOutsideTheModel()
        let catalog = try XCTUnwrap(answering, file: file, line: line)
        let cold = MusicDiscoveryEngine.RecommendationSnapshot(
            songs: [], recentSongs: [], historyEntries: [], now: now, excludedSongIDs: library.dislikedSongIDs
        )
        picture.cold = answered(await MusicDiscoveryCatalogTable.compute(catalog) { pass in
            try pass.dailyRecommendations(from: cold, limit: 12)
        }, "cold start") ?? []
        for theme in Self.heroThemes {
            let hero = await MusicDiscoveryEngine.catalogHeroSongCandidates(
                in: library, rankedLimit: HomeHeroRecommendationPolicy.rankedSongLimit, theme: theme, minimumCount: 6,
                day: 20_261_128, round: 1, previous: previous, history: history, now: now
            )
            picture.hero.append(answered(hero, "hero \(theme)")?.map(\.id) ?? [])
        }
        let answeringPool = await SimilarTrackLibrary.answering(library, fallback: .unanswered)
        let pool = try XCTUnwrap(answeringPool, file: file, line: line)
        guard case .catalog = pool else {
            XCTFail("Last.fm matching reads the catalog while the model is out", file: file, line: line)
            return picture
        }
        let fed = try await pool.feeding(lastFmPass(lastFmSongs), excluding: library.dislikedSongIDs)
        let result = fed.result(songsPerArtist: 2)
        let matched = try await pool.songs(withIDs: Set(result.trackSongIDs.compactMap { $0 } + result.artistSongIDs.joined()))
        picture.lastFm = lastFmPicture(result, matched)
        return picture
    }

    private func assertSame(
        _ actual: Picture, _ expected: Picture, _ step: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        func ids(_ lists: [[MusicDiscoveryResult]]) -> [[String]] { lists.map { $0.map(\.song.id) } }
        XCTAssertEqual(ids(actual.similar), ids(expected.similar), "\(step): similar songs", file: file, line: line)
        XCTAssertEqual(actual.similar, expected.similar, "\(step): similar songs (songs, scores, reasons)", file: file, line: line)
        XCTAssertEqual(ids(actual.radio), ids(expected.radio), "\(step): song radio", file: file, line: line)
        XCTAssertEqual(actual.radio, expected.radio, "\(step): song radio (songs, scores, reasons)", file: file, line: line)
        XCTAssertEqual(ids(actual.daily), ids(expected.daily), "\(step): daily recommendations", file: file, line: line)
        XCTAssertEqual(actual.daily, expected.daily, "\(step): daily recommendations (whole results)", file: file, line: line)
        XCTAssertEqual(actual.cold.map(\.song.id), expected.cold.map(\.song.id), "\(step): cold start", file: file, line: line)
        XCTAssertEqual(actual.cold, expected.cold, "\(step): cold start (whole results)", file: file, line: line)
        XCTAssertEqual(actual.hero, expected.hero, "\(step): home hero candidates", file: file, line: line)
        XCTAssertEqual(actual.lastFm, expected.lastFm, "\(step): Last.fm matches", file: file, line: line)
    }

    /// 表的每一行每一列(与 Kit 的 `LibraryCatalogDiscoveryTests.picture` 同一个写法)。
    private func tablePicture(_ table: DiscoveryFeatureTable) -> [String] {
        (0..<table.count).map { position in
            [table.ids[position], table.titles[position], "\(table.dateAdded[position].timeIntervalSinceReferenceDate)",
             "\(table.duration[position])", "\(table.year[position] ?? -1)", "\(table.artistIdentity[position])",
             "\(table.albumIdentity[position])", "\(table.albumTitle[position])", "\(table.artistName[position])",
             "\(table.genre[position])", "\(table.folder[position])", "\(table.source[position])", "\(table.playable[position])",
             "\(table.hasCoverArt[position])", "\(table.hasArtistName[position])", "\(table.hasAlbumTitle[position])",
             "\(table.hasGenre[position])"].joined(separator: "|")
        } + [table.textKeys.entries.map { "\($0.text)=\($0.key)" }.joined(separator: ",")]
    }

    func testDiscoveryFromTheCatalogEqualsTheLoadedLibrary() async throws {
        let prefix = "r1e"
        let songs = Self.fixture(prefix: prefix)
        let extra = discoveryFixture(prefix, count: 151)
        let library = try makeLaunchedTwin(prefix, songs: songs, extra: extra).library
        await assertShadowMatches(library, "fixture")
        // 不喜欢的两首:原本会进相似、推荐的候选。
        library.setDisliked(songID: extra[4].id, isDisliked: true)
        library.setDisliked(songID: extra[14].id, isDisliked: true)
        for index in [3, 40, 61] { library.recordPlayback(of: extra[index].id) }
        let history = history(extra, prefix)
        let seeds = [extra[3], extra[40], extra[7], extra[151 + 2], songs[0], outsider(prefix, like: extra[8])]
        let previous: Set<String> = [extra[10].id, extra[22].id]

        let loaded = try await loadedPicture(library, seeds: seeds, history: history, previous: previous, lastFmSongs: extra)
        XCTAssertTrue(loaded.similar.allSatisfy { !$0.isEmpty }, "every seed has similar songs")
        XCTAssertEqual(loaded.radio[1].count, 48, "a full radio")
        XCTAssertEqual(loaded.daily[0].count, 12)
        XCTAssertFalse(loaded.daily.joined().contains { [extra[4].id, extra[14].id].contains($0.song.id) }, "dislikes stay out")
        XCTAssertFalse(loaded.lastFm.isEmpty)
        let musicIDs = library.musicSongs.map(\.id)
        let loadedTable = tablePicture(try XCTUnwrap(DiscoveryFeatureColumns(songs: library.musicSongs)).makeTable())
        let before = try await releaseForReal(library)

        let releasedCatalog = await library.continuationCatalogOutsideTheModel()
        let catalog = try XCTUnwrap(releasedCatalog)
        let visibleMusic = try catalog.songIDs(atRowids: Array(catalog.rowList(.visibleMusic).rowids)).compactMap { $0 }
        XCTAssertEqual(visibleMusic, musicIDs, "the catalog's music list is the in-memory music list, in order")
        let builds = MusicDiscoveryCatalogTable.snapshotForTesting.builds
        let released = try await catalogPicture(library, seeds: seeds, history: history, previous: previous, lastFmSongs: extra)
        assertSame(released, loaded, "after a real release")
        XCTAssertEqual(MusicDiscoveryCatalogTable.snapshotForTesting.builds, builds + 1, "one table for the whole round")
        let builtTable = await MusicDiscoveryCatalogTable.table(for: catalog)
        let table = try XCTUnwrap(builtTable)
        XCTAssertEqual(tablePicture(table), loadedTable, "the same table the loaded path builds")
        // 同步的那个入口(Mac 相似歌曲浮层):表在手时照样答,与参照答案相同。
        XCTAssertEqual(MusicDiscoveryEngine.similarSongs(to: seeds[0], in: library, history: history, limit: 30), loaded.similar[1])
        assertNoLoadAndNoArrayRead(library, since: before, "discovery while released")
    }

    func testANeverLoadedLaunchAnswersDiscoveryFromTheCatalog() async throws {
        let prefix = "r1n"
        let songs = Self.fixture(prefix: prefix)
        let extra = discoveryFixture(prefix, count: 163)
        let (source, storage) = try makeLaunchedTwin(prefix, songs: songs, extra: extra)
        await assertShadowMatches(source, "fixture")
        source.setDisliked(songID: extra[4].id, isDisliked: true)
        for index in [3, 40] { source.recordPlayback(of: extra[index].id) }
        source.markPortableSnapshotDirtyForTesting()
        guard case .success = await source.persistNowAndWait(materializePortableSnapshot: true) else {
            throw XCTSkip("the fixture did not persist")
        }
        await source.waitForCatalogMirror()
        await source.stopCatalogMirror()
        let history = history(extra, prefix)
        let seeds = [extra[3], extra[40], extra[163 + 1], outsider(prefix, like: extra[9])]
        let previous: Set<String> = [extra[12].id]

        let neverLoaded = await launch(try copyOfDirectory(storage, "\(prefix)-never"), unloaded: true)
        let launchedLoaded = await launch(try copyOfDirectory(storage, "\(prefix)-loaded"), unloaded: false)
        try await waitUntilUsable(neverLoaded)
        try await waitUntilReady(launchedLoaded)
        let expected = try await loadedPicture(
            launchedLoaded, seeds: seeds, history: history, previous: previous, lastFmSongs: extra
        )
        let before = TwinBaseline()
        let actual = try await catalogPicture(neverLoaded, seeds: seeds, history: history, previous: previous, lastFmSongs: extra)
        assertSame(actual, expected, "a launch from persisted storage")
        assertNoLoadAndNoArrayRead(neverLoaded, since: before, "discovery in a persisted launch")
    }

    func testWhenTheCatalogCannotAnswerNothingIsTakenForNone() async throws {
        let prefix = "r1x"
        let songs = Self.fixture(prefix: prefix)
        let extra = discoveryFixture(prefix, count: 177)
        let library = try makeLaunchedTwin(prefix, songs: songs, extra: extra).library
        await assertShadowMatches(library, "fixture")
        let history = history(extra, prefix)
        let seed = extra[3]
        let expectedSimilar = try arraySimilarSongs(to: seed, in: library, history: history, limit: 30)
        let expectedRadio = try arraySongRadio(from: seed, in: library, history: history, limit: 48, now: now)
        MusicDiscoveryEngine.releaseFeatureIndex()
        var before = try await releaseForReal(library)

        MusicDiscoveryCatalogTable.setRefusesForTesting(true)
        let similar = await MusicDiscoveryEngine.similarSongsAnswer(to: seed, in: library, history: history, limit: 30, fallback: .unanswered)
        XCTAssertNil(similar, "cannot answer: nil, not empty")
        let radio = await MusicDiscoveryEngine.songRadioAnswer(from: seed, in: library, history: history, now: now, fallback: .unanswered)
        XCTAssertNil(radio)
        let daily = await MusicDiscoveryEngine.catalogDailyRecommendations(in: library, history: history, now: now)
        XCTAssertNil(daily)
        let hero = await MusicDiscoveryEngine.catalogHeroSongCandidates(
            in: library, rankedLimit: 50, theme: .daily, minimumCount: 6, day: 1, round: 0, previous: [], history: history, now: now
        )
        XCTAssertNil(hero)
        let sirisAnswer = await MusicDiscoveryEngine.songRadioAnswer(from: seed, in: library, limit: 48, within: .seconds(5))
        XCTAssertNil(sirisAnswer, "Siri: cannot answer now")
        let heldRefused = await MusicDiscoveryEngine.songRadioAnswer(
            from: seed, in: library, history: history, limit: 48, now: now, fallback: .hold(.userAction)
        )
        XCTAssertNil(heldRefused, "cannot answer: nil, never empty")
        // 同步入口:表还没建时先空着;在主线程外把表建起来之后就答。
        XCTAssertEqual(MusicDiscoveryEngine.similarSongs(to: seed, in: library, history: history, limit: 30), [])
        assertNoLoadAndNoArrayRead(library, since: before, "cannot answer")
        let releasedCatalog = await library.continuationCatalogOutsideTheModel()
        let catalog = try XCTUnwrap(releasedCatalog)
        _ = await MusicDiscoveryCatalogTable.table(for: catalog)
        XCTAssertEqual(MusicDiscoveryEngine.similarSongs(to: seed, in: library, history: history, limit: 30), expectedSimilar,
                       "the synchronous entry answers once the table is there")
        assertNoLoadAndNoArrayRead(library, since: before, "the synchronous entry")

        MusicDiscoveryCatalogTable.setRefusesForTesting(false)
        before = try await releaseForReal(library)
        let answered = await MusicDiscoveryEngine.songRadioAnswer(from: seed, in: library, history: history, now: now, fallback: .unanswered)
        XCTAssertEqual(answered, expectedRadio, "the catalog answers again")
        assertNoLoadAndNoArrayRead(library, since: before, "answering again")
    }

    func testTheCatalogTableFollowsTheCatalogRevision() async throws {
        let prefix = "r1v"
        let songs = Self.fixture(prefix: prefix)
        let extra = discoveryFixture(prefix, count: 139)
        let library = try makeLaunchedTwin(prefix, songs: songs, extra: extra).library
        await assertShadowMatches(library, "fixture")
        let history = history(extra, prefix)
        let seed = extra[5]
        _ = try await releaseForReal(library)
        let releasedCatalog = await library.continuationCatalogOutsideTheModel()
        let catalog = try XCTUnwrap(releasedCatalog)
        let first = await MusicDiscoveryEngine.similarSongsAnswer(to: seed, in: library, history: history, limit: 30, fallback: .unanswered)
        XCTAssertNotNil(first)
        let builds = MusicDiscoveryCatalogTable.snapshotForTesting.builds
        _ = await MusicDiscoveryEngine.songRadioAnswer(from: seed, in: library, history: history, now: now, fallback: .unanswered)
        XCTAssertEqual(MusicDiscoveryCatalogTable.snapshotForTesting.builds, builds, "the same version: no rebuild")
        let revisionBefore = try catalog.revision()

        var twin = seed
        twin.id = "\(prefix)-twin"
        twin.title = "Twin of \(seed.title)"
        twin.filePath = "Music/twin/\(prefix).flac"
        library.addSongs([twin], affectedSourceIDs: [Self.sourceA])
        await assertShadowMatches(library, "after adding a song")
        let expected = try arraySimilarSongs(to: seed, in: library, history: history, limit: 30)
        XCTAssertTrue(expected.contains { $0.song.id == twin.id }, "the new song is the most similar one")
        let before = try await releaseForReal(library)
        XCTAssertNotEqual(try catalog.revision(), revisionBefore)
        let after = await MusicDiscoveryEngine.similarSongsAnswer(to: seed, in: library, history: history, limit: 30, fallback: .unanswered)
        XCTAssertEqual(after, expected, "rebuilt for the new version; the same as loaded")
        XCTAssertEqual(MusicDiscoveryCatalogTable.snapshotForTesting.builds, builds + 1)
        assertNoLoadAndNoArrayRead(library, since: before, "after the catalog changed")
    }

    // MARK: - R2: the table reused, keyed on what it reads, passive callers during writes

    /// 目录里可见音乐整首解码之后按装着模型时的建法建的表(目录直接写过、没经过模型时的参照)。
    private func catalogReferencePicture(_ catalog: LibraryCatalog) throws -> [String] {
        let songs = try catalog.songs(rowids: Array(catalog.rowList(.visibleMusic).rowids))
        return tablePicture(try XCTUnwrap(DiscoveryFeatureColumns(songs: songs)).makeTable())
    }

    private func loadedTablePicture(_ library: MusicLibrary) throws -> [String] {
        tablePicture(try XCTUnwrap(DiscoveryFeatureColumns(songs: library.musicSongs)).makeTable())
    }

    /// 放掉之后再问:落盘的那份映射回来,不重建,字节相同;重新启动(同一个目录,另一个库对象、另一个目录对象)之后
    /// 也一样;换成一份拷贝(另一个目录文件)才重建。每一次答案都与装着模型时相同,不装、不读整库数组。
    func testTheTableIsMappedBackAfterAReleaseAndAfterARelaunch() async throws {
        let prefix = "r2m"
        let songs = Self.fixture(prefix: prefix)
        let extra = discoveryFixture(prefix, count: 149)
        let (source, storage) = try makeLaunchedTwin(prefix, songs: songs, extra: extra)
        await assertShadowMatches(source, "fixture")
        source.setDisliked(songID: extra[4].id, isDisliked: true)
        source.recordPlayback(of: extra[3].id)
        source.markPortableSnapshotDirtyForTesting()
        guard case .success = await source.persistNowAndWait(materializePortableSnapshot: true) else {
            throw XCTSkip("the fixture did not persist")
        }
        await source.waitForCatalogMirror()
        let history = history(extra, prefix)
        let seeds = [extra[3], extra[40], extra[149 + 1], outsider(prefix, like: extra[9])]
        let previous: Set<String> = [extra[12].id]
        let expected = try await loadedPicture(source, seeds: seeds, history: history, previous: previous, lastFmSongs: extra)
        let loadedTable = try loadedTablePicture(source)

        MusicDiscoveryEngine.releaseFeatureIndex()
        let before = try await releaseForReal(source)
        let first = try await catalogPicture(source, seeds: seeds, history: history, previous: previous, lastFmSongs: extra)
        assertSame(first, expected, "the first build")
        let answering = await source.continuationCatalogOutsideTheModel()
        let catalog = try XCTUnwrap(answering)
        let builtTable = await MusicDiscoveryCatalogTable.table(for: catalog)
        XCTAssertEqual(tablePicture(try XCTUnwrap(builtTable)), loadedTable)
        let bytes = try Data(contentsOf: MusicDiscoveryCatalogTable.fileURLForTesting)
        let afterBuild = MusicDiscoveryCatalogTable.snapshotForTesting

        // 退后台、内存告警:在手的那份放掉,文件留着;再问时映射回来。
        MusicDiscoveryEngine.releaseFeatureIndex()
        XCTAssertNil(MusicDiscoveryCatalogTable.snapshotForTesting.key)
        let again = try await catalogPicture(source, seeds: seeds, history: history, previous: previous, lastFmSongs: extra)
        assertSame(again, expected, "after a release")
        XCTAssertEqual(MusicDiscoveryCatalogTable.snapshotForTesting.builds, afterBuild.builds, "no rebuild after a release")
        XCTAssertEqual(MusicDiscoveryCatalogTable.snapshotForTesting.mapBacks, afterBuild.mapBacks + 1, "mapped back once")
        XCTAssertEqual(try Data(contentsOf: MusicDiscoveryCatalogTable.fileURLForTesting), bytes, "the same table bytes")
        let mappedTable = await MusicDiscoveryCatalogTable.table(for: catalog)
        XCTAssertEqual(tablePicture(try XCTUnwrap(mappedTable)), loadedTable)
        XCTAssertTrue(mappedTable?.isMapped == true)
        assertNoLoadAndNoArrayRead(source, since: before, "after a release")

        // 重新启动:同一个目录,新的库与目录对象,进程里没有在手的那份。
        await source.stopCatalogMirror()
        MusicDiscoveryEngine.releaseFeatureIndex()
        let relaunched = await launch(storage, unloaded: true)
        try await waitUntilUsable(relaunched)
        let beforeRelaunch = MusicDiscoveryCatalogTable.snapshotForTesting
        let relaunchStatistics = TwinBaseline()
        let afterRelaunch = try await catalogPicture(
            relaunched, seeds: seeds, history: history, previous: previous, lastFmSongs: extra
        )
        assertSame(afterRelaunch, expected, "after a relaunch")
        XCTAssertEqual(MusicDiscoveryCatalogTable.snapshotForTesting.builds, beforeRelaunch.builds, "no rebuild after a relaunch")
        XCTAssertEqual(MusicDiscoveryCatalogTable.snapshotForTesting.mapBacks, beforeRelaunch.mapBacks + 1)
        assertNoLoadAndNoArrayRead(relaunched, since: relaunchStatistics, "after a relaunch")

        // 一份拷贝是另一个目录文件:不认,重建,答案照样相同。
        await relaunched.stopCatalogMirror()
        MusicDiscoveryEngine.releaseFeatureIndex()
        let copied = await launch(try copyOfDirectory(storage, "\(prefix)-copy"), unloaded: true)
        try await waitUntilUsable(copied)
        let beforeCopy = MusicDiscoveryCatalogTable.snapshotForTesting
        let fromCopy = try await catalogPicture(copied, seeds: seeds, history: history, previous: previous, lastFmSongs: extra)
        assertSame(fromCopy, expected, "a copied catalog file")
        XCTAssertEqual(MusicDiscoveryCatalogTable.snapshotForTesting.builds, beforeCopy.builds + 1, "another catalog file: rebuilt")
    }

    func testADamagedOrForeignTableFileIsRebuilt() async throws {
        let prefix = "r2d"
        let songs = Self.fixture(prefix: prefix)
        let extra = discoveryFixture(prefix, count: 141)
        let library = try makeLaunchedTwin(prefix, songs: songs, extra: extra).library
        await assertShadowMatches(library, "fixture")
        let history = history(extra, prefix)
        let seed = extra[6]
        let expected = try arraySimilarSongs(to: seed, in: library, history: history, limit: 30)
        let loadedTable = try loadedTablePicture(library)
        let before = try await releaseForReal(library)
        let answering = await library.continuationCatalogOutsideTheModel()
        let catalog = try XCTUnwrap(answering)
        let builtTable = await MusicDiscoveryCatalogTable.table(for: catalog)
        let built = try XCTUnwrap(builtTable)
        let url = MusicDiscoveryCatalogTable.fileURLForTesting
        let good = try Data(contentsOf: url)
        let key = try catalog.discoveryTableKey()
        let columns = try XCTUnwrap(DiscoveryFeatureColumns(songs: catalog.songs(rowids: Array(catalog.rowList(.visibleMusic).rowids))))
        var flipped = good
        flipped[good.count - 20] ^= 0x10
        let damages: [(String, () throws -> Void)] = [
            ("truncated", { try good.prefix(good.count / 2).write(to: url) }),
            ("one flipped bit", { try flipped.write(to: url) }),
            ("garbage", { try Data(repeating: 0x5A, count: good.count).write(to: url) }),
            ("empty", { try Data().write(to: url) }),
            ("removed", { try FileManager.default.removeItem(at: url) }),
            ("another catalog's table", {
                _ = try DiscoveryFeatureTable.writePersisted(columns, to: url, identity: "another catalog", key: key.revision)
            }),
            ("the loaded path's file", {
                _ = try DiscoveryFeatureTable.writeMapped(columns, to: url, revision: UInt64(bitPattern: key.revision))
            }),
        ]
        XCTAssertEqual(built.count, columns.count)
        for (label, damage) in damages {
            MusicDiscoveryEngine.releaseFeatureIndex()
            try damage()
            let snapshot = MusicDiscoveryCatalogTable.snapshotForTesting
            let answer = await MusicDiscoveryEngine.similarSongsAnswer(
                to: seed, in: library, history: history, limit: 30, fallback: .unanswered
            )
            XCTAssertEqual(answer, expected, "\(label): the same answer")
            XCTAssertEqual(MusicDiscoveryCatalogTable.snapshotForTesting.builds, snapshot.builds + 1, "\(label): rebuilt")
            XCTAssertEqual(MusicDiscoveryCatalogTable.snapshotForTesting.mapBacks, snapshot.mapBacks, "\(label): not mapped")
            let rebuilt = await MusicDiscoveryCatalogTable.table(for: catalog)
            XCTAssertEqual(tablePicture(try XCTUnwrap(rebuilt)), loadedTable, "\(label): the loaded table")
        }
        assertNoLoadAndNoArrayRead(library, since: before, "damaged files")
    }

    /// 只在表读的东西变了时重建:装着模型时补歌词、补码率之后放掉再问,映射回来不重建;改了标题、找到第一张封面之后
    /// 重建。每一次目录建的表都与装着模型的那一份逐列相同,答案也相同。
    func testTheTableIsRebuiltOnlyWhenWhatItReadsChanges() async throws {
        let prefix = "r2k"
        let songs = Self.fixture(prefix: prefix)
        let extra = discoveryFixture(prefix, count: 157)
        let library = try makeLaunchedTwin(prefix, songs: songs, extra: extra).library
        await assertShadowMatches(library, "fixture")
        let history = history(extra, prefix)
        let seed = extra[8]
        _ = try await releaseForReal(library)
        let answeringFirst = await library.continuationCatalogOutsideTheModel()
        let firstCatalog = try XCTUnwrap(answeringFirst)
        _ = await MusicDiscoveryCatalogTable.table(for: firstCatalog)
        let coverless = try XCTUnwrap(extra.first { $0.coverArtFileName == nil && $0.sourceID == Self.sourceA })
        func edit(_ id: String, _ change: @escaping @Sendable (inout Song) -> Void) -> @MainActor (MusicLibrary) -> Void {
            { library in
                guard var song = library.song(id: id) else { return XCTFail("no song \(id)") }
                change(&song)
                library.replaceSongs([song])
            }
        }
        let writes: [(String, Bool, @MainActor (MusicLibrary) -> Void)] = [
            ("lyrics text", false, { $0.updateLyricsText([extra[3].id: "la la la"]) }),
            ("bit rate", false, edit(extra[5].id) { $0.bitRate = 1_411 }),
            ("title", true, edit(extra[7].id) { $0.title = "Renamed Track" }),
            ("first cover", true, edit(coverless.id) { $0.coverArtFileName = "found-cover.jpg" }),
        ]
        for (label, rebuilds, write) in writes {
            write(library)
            await library.waitForPendingIndex()
            await assertShadowMatches(library, label)
            let loadedSongs = library.musicSongs.map { library.song(id: $0.id) ?? $0 }
            let loadedTable = tablePicture(try XCTUnwrap(DiscoveryFeatureColumns(songs: loadedSongs)).makeTable())
            let expected = try arraySimilarSongs(to: seed, in: library, history: history, limit: 30)
            MusicDiscoveryEngine.releaseFeatureIndex()
            let before = try await releaseForReal(library)
            let snapshot = MusicDiscoveryCatalogTable.snapshotForTesting
            let answer = await MusicDiscoveryEngine.similarSongsAnswer(
                to: seed, in: library, history: history, limit: 30, fallback: .unanswered
            )
            XCTAssertEqual(answer?.map(\.song.id), expected.map(\.song.id), "\(label): the same songs as loaded, in order")
            XCTAssertEqual(answer?.map(\.score), expected.map(\.score), "\(label): the same scores")
            let answering = await library.continuationCatalogOutsideTheModel()
            let catalog = try XCTUnwrap(answering)
            let table = await MusicDiscoveryCatalogTable.table(for: catalog)
            XCTAssertEqual(tablePicture(try XCTUnwrap(table)), loadedTable, "\(label): the loaded table, column by column")
            let after = MusicDiscoveryCatalogTable.snapshotForTesting
            XCTAssertEqual(after.builds, snapshot.builds + (rebuilds ? 1 : 0), "\(label): rebuilt = \(rebuilds)")
            XCTAssertEqual(after.mapBacks, snapshot.mapBacks + (rebuilds ? 0 : 1), "\(label): mapped back = \(!rebuilds)")
            assertNoLoadAndNoArrayRead(library, since: before, label)
        }
    }

    func testPassiveCallersKeepThePreviousTableWhileTheCatalogIsBeingWritten() async throws {
        let prefix = "r2p"
        let songs = Self.fixture(prefix: prefix)
        let extra = discoveryFixture(prefix, count: 133)
        let library = try makeLaunchedTwin(prefix, songs: songs, extra: extra).library
        await assertShadowMatches(library, "fixture")
        let history = history(extra, prefix)
        for index in [3, 40] { library.recordPlayback(of: extra[index].id) }
        let before = try await releaseForReal(library)
        let answering = await library.continuationCatalogOutsideTheModel()
        let catalog = try XCTUnwrap(answering)
        let builtFirst = await MusicDiscoveryCatalogTable.table(for: catalog)
        let firstTable = try XCTUnwrap(builtFirst)
        let firstPicture = tablePicture(firstTable)
        let snapshot = MusicDiscoveryCatalogTable.snapshotForTesting
        let catalogSnapshot = MusicDiscoveryEngine.catalogRecommendationSnapshot(in: library, history: history, now: now)

        // 一批写进目录(表读的东西变了),紧接着首页来问。
        var song = try XCTUnwrap(catalog.songs(ids: [extra[20].id], scope: .visibleMusic).first)
        song.title = "Arrived in a scan batch"
        song.artistName = "Ada"
        try catalog.apply(upserts: [song])
        let moving = try catalog.discoveryTableKey()
        XCTAssertNotNil(moving.changedAt)
        let passive = await MusicDiscoveryCatalogTable.table(for: catalog, freshness: .settled)
        XCTAssertEqual(tablePicture(try XCTUnwrap(passive)), firstPicture, "passive: the previous table")
        XCTAssertEqual(MusicDiscoveryCatalogTable.snapshotForTesting.builds, snapshot.builds, "passive: no build")
        XCTAssertEqual(MusicDiscoveryCatalogTable.snapshotForTesting.previousAnswers, snapshot.previousAnswers + 1)
        let home = await MusicDiscoveryEngine.catalogDailyRecommendations(in: library, history: history, limit: 12, now: now)
        let fromPrevious = try MusicDiscoveryCatalogPass(table: firstTable, catalog: catalog)
            .dailyRecommendations(from: catalogSnapshot, limit: 12)
        XCTAssertEqual(home, fromPrevious, "Home For-you answers from the previous table while the catalog moves")

        // 用户点的:此刻的表。
        let explicit = await MusicDiscoveryCatalogTable.table(for: catalog)
        XCTAssertEqual(tablePicture(try XCTUnwrap(explicit)), try catalogReferencePicture(catalog), "explicit: the current table")
        XCTAssertEqual(MusicDiscoveryCatalogTable.snapshotForTesting.builds, snapshot.builds + 1)

        // 又一批,安静了一会儿之后首页再问:此刻的表。
        song.title = "Second batch"
        try catalog.apply(upserts: [song])
        let quietAt = try XCTUnwrap(try catalog.discoveryTableKey().changedAt)
            .addingTimeInterval(DiscoveryTableFreshnessPolicy.quietInterval + 0.5)
        MusicDiscoveryCatalogTable.setNowForTesting { quietAt }
        let settled = await MusicDiscoveryCatalogTable.table(for: catalog, freshness: .settled)
        XCTAssertEqual(tablePicture(try XCTUnwrap(settled)), try catalogReferencePicture(catalog), "quiet: the current table")
        XCTAssertEqual(MusicDiscoveryCatalogTable.snapshotForTesting.builds, snapshot.builds + 2)
        MusicDiscoveryCatalogTable.setNowForTesting(nil)
        assertNoLoadAndNoArrayRead(library, since: before, "passive callers during writes")
    }

    // MARK: - R2: the recommendations page and Mac Home For-you

    func testTheRecommendationsPageAndMacHomeAnswerFromTheCatalog() async throws {
        let prefix = "r2r"
        let songs = Self.fixture(prefix: prefix)
        let extra = discoveryFixture(prefix, count: 171)
        let library = try makeLaunchedTwin(prefix, songs: songs, extra: extra).library
        await assertShadowMatches(library, "fixture")
        library.setDisliked(songID: extra[14].id, isDisliked: true)
        for index in [3, 40, 61] { library.recordPlayback(of: extra[index].id) }
        let pools = [36, 60, AIRecommendationRequest.maximumCandidates]
        var loaded: [[MusicDiscoveryResult]] = []
        for limit in pools {
            let answer = await AIRecommendationLibraryView.localRecommendations(in: library, limit: limit)
            let expected = MusicDiscoveryEngine.dailyRecommendations(
                from: arrayRecommendationSnapshot(library, now: Date()).makeInput(), limit: limit
            )
            XCTAssertEqual(answer, expected, "the page computes the same candidates as the array snapshot")
            loaded.append(expected)
        }
        XCTAssertEqual(loaded[0].count, 36)
        let macHomeLoaded = MusicDiscoveryEngine.dailyRecommendations(
            from: arrayRecommendationSnapshot(library, now: Date()).makeInput(), limit: 12
        )
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "r2-mac-home-\(UUID().uuidString)"))

        var before = try await releaseForReal(library)
        for (index, limit) in pools.enumerated() {
            let answer = await AIRecommendationLibraryView.localRecommendations(in: library, limit: limit)
            XCTAssertEqual(answer, loaded[index], "released: the page's candidates, limit \(limit)")
        }
        let key = AIRecommendationLibraryView.libraryRevisionKey(library)
        XCTAssertTrue(key.hasPrefix("catalog-"), "the refresh key follows the catalog")
        let macHome = await MacHomeForYouCatalog.fromCatalog(in: library, defaults: defaults)
        XCTAssertEqual(macHome, macHomeLoaded, "Mac Home For-you equals the array reference")
        XCTAssertEqual(MacHomeRecommendationMemory.savedEntries(defaults: defaults).map(\.songID), macHomeLoaded.map(\.song.id))
        XCTAssertEqual(MacHomeForYouCatalog.provisional(current: macHomeLoaded, in: library).map(\.song.id),
                       macHomeLoaded.map(\.song.id), "the shown set stays while the catalog computes")
        assertNoLoadAndNoArrayRead(library, since: before, "the recommendations page and Mac Home while released")

        // 补一首歌词(直接写进目录):页面的刷新键跟着目录动。
        library.updateLyricsText([extra[30].id: "lyrics written to catalog"])
        for _ in 0..<100 where AIRecommendationLibraryView.libraryRevisionKey(library) == key {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotEqual(AIRecommendationLibraryView.libraryRevisionKey(library), key, "a catalog write moves the refresh key")

        // 目录答不了:Mac 首页与推荐页均返回 nil(绝不拿空列表当答案),恢复目录后重新返回候选。
        MusicDiscoveryCatalogTable.setRefusesForTesting(true)
        let untouched = UserDefaults(suiteName: "r2-mac-home-refused-\(UUID().uuidString)")!
        let refused = await MacHomeForYouCatalog.fromCatalog(in: library, defaults: untouched)
        XCTAssertNil(refused, "cannot answer: nil, not an empty For-you")
        XCTAssertTrue(MacHomeRecommendationMemory.savedEntries(defaults: untouched).isEmpty, "nothing saved")
        let refusedPage = await AIRecommendationLibraryView.localRecommendations(in: library, limit: 36)
        XCTAssertNil(refusedPage, "cannot answer: nil, not an empty recommendations list")
        MusicDiscoveryCatalogTable.setRefusesForTesting(false)
        before = try await releaseForReal(library)
        let recoveredPage = await AIRecommendationLibraryView.localRecommendations(in: library, limit: 36)
        XCTAssertEqual(recoveredPage, loaded[0])
        assertNoLoadAndNoArrayRead(library, since: before, "the catalog answers again")

        XCTAssertEqual(LibraryReadyContent<EmptyView>.readiness(for: .recommendations), .catalog)
        XCTAssertEqual(MacPageKind.section(.recommendations).readiness, .catalog)
        XCTAssertEqual(MacPageKind.recommendationsPanel.readiness, .catalog)
    }

    func testAutoContinuationAnswersFromTheCatalogTable() async throws {
        let prefix = "r2c"
        let songs = Self.fixture(prefix: prefix)
        let extra = discoveryFixture(prefix, count: 161)
        let library = try makeLaunchedTwin(prefix, songs: songs, extra: extra).library
        await assertShadowMatches(library, "fixture")
        let seedSets: [[Song]] = [[extra[3]], [extra[17], extra[40], extra[5]], [outsider(prefix, like: extra[8]), extra[90]], [songs[0]]]
        let recent: Set<String> = [extra[4].id, extra[19].id, extra[61].id]
        let limit = QueueContinuationPolicy.batchSize
        func excluded(_ seeds: [Song]) -> Set<String> { Set(seeds.map(\.id)).union([extra[6].id, extra[29].id]) }
        let expected = seedSets.map { seeds in
            MusicDiscoveryEngine.continuationSongIDs(
                seeds: seeds, songs: library.musicSongs, revision: 1,
                recentIDs: recent, excluding: excluded(seeds), limit: limit
            )
        }
        XCTAssertTrue(expected.allSatisfy { $0.count == limit }, "full batches from the rankings, no random fill")
        let before = try await releaseForReal(library)
        let answering = await library.continuationCatalogOutsideTheModel()
        let catalog = try XCTUnwrap(answering)
        let builds = MusicDiscoveryCatalogTable.snapshotForTesting.builds
        for round in 0..<2 {
            if round == 1 { MusicDiscoveryEngine.releaseFeatureIndex() }
            for (index, seeds) in seedSets.enumerated() {
                let ids = await MusicDiscoveryEngine.continuationSongIDsAnswer(
                    seeds: seeds, catalog: catalog, recentIDs: recent, excluding: excluded(seeds), limit: limit
                )
                XCTAssertEqual(ids, expected[index], "round \(round), seeds #\(index)")
            }
        }
        XCTAssertEqual(MusicDiscoveryCatalogTable.snapshotForTesting.builds, builds + 1, "one build; after the release it maps back")
        for (index, seeds) in seedSets.enumerated() {
            let ids = try catalog.readingOneVersion { read in
                try MusicDiscoveryEngine.continuationSongIDsFromTheCatalog(
                    seeds: seeds, read: read, recentIDs: recent, excluding: excluded(seeds), limit: limit
                )
            }.value
            XCTAssertEqual(ids, expected[index], "one version read, seeds #\(index)")
        }
        assertNoLoadAndNoArrayRead(library, since: before, "continuation on the catalog table")
    }

    func testRecommendationPageLoadMoreKeepsTopStatusStableAndComputesAdaptiveColumns() {
        XCTAssertTrue(
            AIRecommendationLibraryView.shouldShowActionableStatus(
                feedback: .loading,
                isPartial: false,
                isLoadingMore: false,
                loadMoreFailed: false,
                hasOrderedSongs: false
            )
        )
        XCTAssertFalse(
            AIRecommendationLibraryView.shouldShowActionableStatus(
                feedback: .loading,
                isPartial: false,
                isLoadingMore: true,
                loadMoreFailed: false,
                hasOrderedSongs: true
            )
        )
        XCTAssertFalse(
            AIRecommendationLibraryView.shouldShowActionableStatus(
                feedback: .localFallback(providerName: nil, fallbackDepth: 0, reason: .unavailable),
                isPartial: false,
                isLoadingMore: false,
                loadMoreFailed: true,
                hasOrderedSongs: true
            )
        )
        XCTAssertTrue(
            AIRecommendationLibraryView.shouldShowActionableStatus(
                feedback: .localFallback(providerName: nil, fallbackDepth: 0, reason: .unavailable),
                isPartial: false,
                isLoadingMore: false,
                loadMoreFailed: false,
                hasOrderedSongs: false
            )
        )
        XCTAssertTrue(
            AIRecommendationLibraryView.shouldShowActionableStatus(
                feedback: .success(summary: "", providerName: "Test", fallbackDepth: 0, scene: .automatic, isCached: false),
                isPartial: true,
                isLoadingMore: false,
                loadMoreFailed: false,
                hasOrderedSongs: true
            )
        )

        XCTAssertEqual(AIRecommendationLibraryView.columnCount(forWidth: 0, minimumWidth: 320, spacing: 24), 1)
        XCTAssertEqual(AIRecommendationLibraryView.columnCount(forWidth: .nan, minimumWidth: 320, spacing: 24), 1)
        XCTAssertEqual(AIRecommendationLibraryView.columnCount(forWidth: 353, minimumWidth: 320, spacing: 24), 1)
        XCTAssertEqual(AIRecommendationLibraryView.columnCount(forWidth: 664, minimumWidth: 320, spacing: 24), 2)
        XCTAssertEqual(AIRecommendationLibraryView.columnCount(forWidth: 1010, minimumWidth: 320, spacing: 24), 3)
    }
}
