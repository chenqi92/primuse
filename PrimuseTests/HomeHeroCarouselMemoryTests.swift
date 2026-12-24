import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 首页顶部轮播重建时：同一组歌停在上次居中的那张、直接亮出来；换了一组就从头来。
@MainActor
final class HomeHeroCarouselMemoryTests: XCTestCase {
    private func songs(_ ids: [String]) -> [Song] {
        ids.map {
            Song(id: $0, title: "Song \($0)", artistName: "Artist", duration: 200, fileFormat: .flac,
                 filePath: "/\($0).flac", sourceID: "source")
        }
    }

    override func setUp() async throws {
        try await super.setUp()
        HomeHeroCarouselMemory.reset()
    }

    override func tearDown() async throws {
        HomeHeroCarouselMemory.reset()
        try await super.tearDown()
    }

    func testNothingRememberedAtFirst() {
        let group = songs(["a", "b", "c"])
        XCTAssertNil(HomeHeroCarouselMemory.centeredIndex(for: group))
        XCTAssertFalse(HomeHeroCarouselMemory.wasRevealed(group))
    }

    func testSameGroupComesBackWhereItWas() {
        let group = songs(["a", "b", "c"])
        HomeHeroCarouselMemory.note(group, centeredIndex: 1, revealed: false)
        XCTAssertEqual(HomeHeroCarouselMemory.centeredIndex(for: group), 1)
        XCTAssertFalse(HomeHeroCarouselMemory.wasRevealed(group))
        HomeHeroCarouselMemory.note(group, centeredIndex: 2, revealed: true)
        HomeHeroCarouselMemory.note(group, centeredIndex: 0, revealed: false)
        XCTAssertEqual(HomeHeroCarouselMemory.centeredIndex(for: group), 0)
        XCTAssertTrue(HomeHeroCarouselMemory.wasRevealed(group))
    }

    func testAnotherGroupStartsOver() {
        HomeHeroCarouselMemory.note(songs(["a", "b", "c"]), centeredIndex: 2, revealed: true)
        let next = songs(["a", "b", "d"])
        XCTAssertNil(HomeHeroCarouselMemory.centeredIndex(for: next))
        XCTAssertFalse(HomeHeroCarouselMemory.wasRevealed(next))
        HomeHeroCarouselMemory.note(next, centeredIndex: 0, revealed: false)
        XCTAssertFalse(HomeHeroCarouselMemory.wasRevealed(next))
        XCTAssertNil(HomeHeroCarouselMemory.centeredIndex(for: songs(["a", "b"])))
    }
}

/// 首页顶部推荐卡第一次还没挑出来时的占位:目录暂时答不了、离开又回来、扫描期间目录一直在变,都要等得到结果。
@MainActor
final class HomeHeroFirstRecommendationTests: XCTestCase {
    private var directory: URL!
    private var suite: String!
    private var defaults: UserDefaults!
    private let config = HomeHeroRecommendationModel.Configuration(content: .songs, songCount: 50, albumCount: 6)

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("HeroFirst-\(UUID().uuidString)")
        suite = "HeroFirst-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        MusicDiscoveryCatalogTable.setRefusesForTesting(false)
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    private func song(_ index: Int) -> Song {
        Song(id: "hero-first-\(index)", title: "Track \(index)", albumTitle: "Album \(index / 3)",
             artistName: "Artist \(index / 3)", duration: 180, fileFormat: .mp3,
             filePath: "Music/\(index).mp3", sourceID: "hero-first-fixture")
    }

    private func makeLibrary() async -> (MusicLibrary, MusicIntelligenceService) {
        let library = MusicLibrary(storageDirectory: directory, searchIndexDefaults: defaults)
        library.addSongs((0..<90).map(song), indexMaintenance: .deferredIncremental)
        await library.waitForPendingIndex()
        let intelligence = MusicIntelligenceService(
            settingsStore: AISettingsStore(defaults: defaults), recommendationReuseDefaults: defaults
        )
        return (library, intelligence)
    }

    /// 目录这一刻答不了:隔一会儿自己再挑,不等下一次目录变化;还没挑完时目录变了也不重来。
    func testTheFirstPickArrivesOnceTheCatalogAnswersWithoutAnyLibraryChange() async throws {
        let (library, intelligence) = await makeLibrary()
        let model = HomeHeroRecommendationModel(defaults: defaults)
        let config = config
        MusicDiscoveryCatalogTable.setRefusesForTesting(true)
        let key = HomeHeroRecommendationModel.catalogKey(for: [model], in: library)
        let refresh = Task { await model.refreshUntilAnswered(configuration: config, library: library, intelligence: intelligence) }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(model.songs.isEmpty)
        XCTAssertFalse(model.hasAnswered, "could not answer is not an answer")
        // 扫描途中的一批只有新扫到的歌,没列出来的不算删掉。
        library.addSongs(
            [song(90)], notifyRemovals: false, pruneMissingSongs: false, indexMaintenance: .deferredIncremental
        )
        await library.waitForPendingIndex()
        XCTAssertEqual(HomeHeroRecommendationModel.catalogKey(for: [model], in: library), key,
                       "a scan that keeps committing does not restart the first pick")

        MusicDiscoveryCatalogTable.setRefusesForTesting(false)
        await refresh.value
        XCTAssertEqual(model.songs.count, 50)
        XCTAssertTrue(model.hasAnswered)
        XCTAssertNotEqual(HomeHeroRecommendationModel.catalogKey(for: [model], in: library), key,
                          "once it has answered it follows the library again")
    }

    /// 离开首页时取消:不再重试,也不记成答过;回来重新挑。
    func testLeavingHomeStopsTheRetriesAndComingBackPicksAgain() async throws {
        let (library, intelligence) = await makeLibrary()
        let model = HomeHeroRecommendationModel(defaults: defaults)
        let config = config
        MusicDiscoveryCatalogTable.setRefusesForTesting(true)
        let first = Task { await model.refreshUntilAnswered(configuration: config, library: library, intelligence: intelligence) }
        try await Task.sleep(for: .milliseconds(200))
        first.cancel()
        await first.value
        XCTAssertFalse(model.hasAnswered)
        XCTAssertFalse(model.isLoading)

        MusicDiscoveryCatalogTable.setRefusesForTesting(false)
        await model.refreshUntilAnswered(configuration: config, library: library, intelligence: intelligence)
        XCTAssertEqual(model.songs.count, 50)
        XCTAssertTrue(model.hasAnswered)
    }
}
