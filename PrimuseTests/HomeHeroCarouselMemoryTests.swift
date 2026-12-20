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
