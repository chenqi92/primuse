import PrimuseKit
import XCTest
@testable import Primuse

/// 首页「有声书」挑出来的书:同一份书架、同样的挑选只挑一次,结果与现挑的一样;书架换了一份就重挑。
@MainActor
final class HomeAudiobooksSelectionTests: XCTestCase {
    private func snapshot(_ titles: [String]) -> SpokenWordLibrarySnapshot {
        let items = titles.enumerated().map { index, title in
            SpokenWordBookItem(id: "\(index)", title: "01", albumTitle: title, duration: 600, sourceID: "s")
        }
        return SpokenWordLibrarySnapshot(books: SpokenWordBookGrouping.books(from: items))
    }

    private func resolve(
        _ snapshot: SpokenWordLibrarySnapshot,
        generation: UInt?,
        cache: ObservedDerivation<HomeAudiobooksSection.SelectionInputs, [SpokenWordLibrarySnapshot.Entry]>,
        limit: Int = 10
    ) -> [String] {
        HomeAudiobooksSection.resolvedEntries(
            snapshot, generation: generation, cache: cache, selectionRawValue: "", shelfOrderRawValue: "",
            limit: limit, excludesInProgressWhenAutomatic: false
        ).map(\.book.title)
    }

    func testTheSameShelfIsResolvedOnceAndMatchesAFreshResolve() {
        let cache = ObservedDerivation<HomeAudiobooksSection.SelectionInputs, [SpokenWordLibrarySnapshot.Entry]>()
        let shelf = snapshot(["Dusk Ledger", "Ember Notes", "Undertow Sample"])
        let fresh = resolve(shelf, generation: nil, cache: cache)

        XCTAssertEqual(resolve(shelf, generation: 1, cache: cache), fresh)
        XCTAssertEqual(resolve(shelf, generation: 1, cache: cache), fresh)
        XCTAssertEqual(cache.computeCount, 1)

        // 放几本变了:重挑。
        XCTAssertEqual(resolve(shelf, generation: 1, cache: cache, limit: 2), Array(fresh.prefix(2)))
        XCTAssertEqual(cache.computeCount, 2)
    }

    func testANewShelfGenerationIsResolvedAgain() {
        let cache = ObservedDerivation<HomeAudiobooksSection.SelectionInputs, [SpokenWordLibrarySnapshot.Entry]>()
        XCTAssertEqual(resolve(snapshot(["Dusk Ledger"]), generation: 1, cache: cache), ["Dusk Ledger"])
        let next = snapshot(["Dusk Ledger", "Ember Notes"])
        XCTAssertEqual(resolve(next, generation: 2, cache: cache), resolve(next, generation: nil, cache: cache))
        XCTAssertEqual(cache.computeCount, 2)
    }
}
