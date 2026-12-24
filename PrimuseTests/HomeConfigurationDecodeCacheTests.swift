import PrimuseKit
import XCTest
@testable import Primuse

/// 首页几份设置的解码缓存：给的与直接解的一样，存档一变就换成新解出来的。
@MainActor
final class HomeConfigurationDecodeCacheTests: XCTestCase {
    func testSchemeFollowsEditsAndSwitchingBackToClassic() {
        let scheme = HomeFreeformScheme(id: "custom", name: "Home", showsSpaceFilterBar: true)
        var workspace = HomeFreeformWorkspace(activeMode: .freeform(schemeID: scheme.id), schemes: [scheme])
        let original = workspace.encoded()
        XCTAssertEqual(HomeConfigurationDecodeCache.activeScheme(original), scheme)
        workspace.schemes[0].showsSpaceFilterBar = false
        XCTAssertEqual(HomeConfigurationDecodeCache.activeScheme(workspace.encoded())?.showsSpaceFilterBar, false)
        workspace.activeMode = .classic
        XCTAssertNil(HomeConfigurationDecodeCache.activeScheme(workspace.encoded()))
        XCTAssertNil(HomeConfigurationDecodeCache.activeScheme("{"))
        XCTAssertEqual(HomeConfigurationDecodeCache.activeScheme(original), scheme)
    }

    func testFilterBarMatchesDirectDecodingAndFollowsChanges() {
        let reordered = HomeFilterBarConfiguration(order: [.radio, .music, .spokenWord, .podcast, .ambient], hidden: [.podcast])
            .encoded()
        for raw in ["", reordered, "", "not json", reordered] {
            XCTAssertEqual(HomeConfigurationDecodeCache.filterBar(raw), HomeFilterBarConfiguration.decode(raw))
        }
    }

    func testSectionLayoutMatchesDirectDecodingAndFollowsChanges() {
        let grid = #"{"rows":{},"columns":{},"itemCounts":{"audiobooks":10},"coverSizes":{},"styles":{"forYou":"list"}}"#
        for raw in ["", grid, grid, "", "{"] {
            XCTAssertEqual(HomeConfigurationDecodeCache.sectionLayout(raw), HomeSectionLayoutConfiguration.decode(raw))
        }
        XCTAssertEqual(HomeConfigurationDecodeCache.sectionLayout(grid).style(for: .forYou), .list)
    }

    func testSectionOrderMatchesDirectDecodingAndFollowsChanges() {
        let moved = HomeSectionConfiguration.encode([.folders, .forYou])
        for raw in ["", moved, "", moved] {
            XCTAssertEqual(HomeConfigurationDecodeCache.sectionOrder(raw), HomeSectionConfiguration.decode(raw))
        }
        let order = HomeConfigurationDecodeCache.sectionOrder(moved)
        XCTAssertLessThan(order.firstIndex(of: .folders) ?? .max, order.firstIndex(of: .forYou) ?? .max)
    }

    /// 更新的版本加的区块、写坏的一项经 iCloud 传过来：跳过它，其余照用户排的顺序，写回去也不丢。
    func testAnUnknownSectionKeepsTheRestOfTheOrder() {
        let front: [HomeSectionKind] = [.stats, .playlists, .folders, .listeningRanking]
        let mine = front + HomeSectionConfiguration.defaultOrder.filter { !front.contains($0) }
        var names = mine.map { "\"\($0.rawValue)\"" }
        names.insert("\"aSectionFromANewerVersion\"", at: 1)
        names.insert("null", at: 4)
        let order = HomeSectionConfiguration.decode("[" + names.joined(separator: ",") + "]")
        XCTAssertEqual(order, mine)
        XCTAssertEqual(HomeSectionConfiguration.decode(HomeSectionConfiguration.encode(order)), mine)
        XCTAssertEqual(HomeSectionConfiguration.decode("{\"order\":[]}"), HomeSectionConfiguration.defaultOrder)
    }
}
