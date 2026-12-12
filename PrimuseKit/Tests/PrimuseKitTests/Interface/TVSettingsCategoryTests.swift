import Foundation
import Testing
@testable import PrimuseKit

@Suite struct TVSettingsCategoryTests {
    @Test func categoriesFollowTheSidebarOrderWithDistinctSymbols() {
        #expect(TVSettingsCategory.allCases == [
            .general, .appearance, .playback, .player, .lyrics, .library, .search, .sync, .about,
        ])
        let symbols = TVSettingsCategory.allCases.map(\.symbolName)
        #expect(Set(symbols).count == symbols.count)
        #expect(!symbols.contains(""))
    }

    @Test func debugRoutesLandOnTheCategoryHoldingTheirSubpage() {
        let routes: [(screen: String?, scrape: String?, requested: String?, expected: TVSettingsCategory)] = [
            (nil, nil, nil, .general),
            ("settings", nil, nil, .general),
            ("effectPicker", nil, nil, .player),
            ("playerBackdrop", nil, nil, .player),
            ("themePicker", nil, nil, .appearance),
            ("diagnostics", nil, nil, .about),
            ("scrobble", nil, nil, .library),
            ("settings", "settings", nil, .library),
            ("settings", nil, "lyrics", .lyrics),
            ("settings", nil, "search", .search),
            ("settings", nil, "nonsense", .general),
            // 直接打开的子页优先：关掉它时焦点要回到它那一行。
            ("themePicker", nil, "sync", .appearance),
        ]
        for route in routes {
            let landing = TVSettingsCategory.debugLanding(
                screen: route.screen, scrapeDebug: route.scrape, requested: route.requested
            )
            #expect(landing == route.expected)
        }
    }

    @Test func menuLeavesSubpagesThenRowsThenTheSettingsPage() {
        for embedded in [false, true] {
            for inColumn in [false, true] {
                #expect(TVSettingsExitPolicy.action(
                    hasOpenSubpage: true, isInCategoryColumn: inColumn, isEmbeddedInSidebar: embedded
                ) == .closeSubpage)
            }
            #expect(TVSettingsExitPolicy.action(
                hasOpenSubpage: false, isInCategoryColumn: false, isEmbeddedInSidebar: embedded
            ) == .returnToCategories)
        }
        #expect(TVSettingsExitPolicy.action(
            hasOpenSubpage: false, isInCategoryColumn: true, isEmbeddedInSidebar: false
        ) == .dismissSettings)
        #expect(TVSettingsExitPolicy.action(
            hasOpenSubpage: false, isInCategoryColumn: true, isEmbeddedInSidebar: true
        ) == .passToSystem)
    }

    @Test func navigationStyleChoiceOnlyStoresWhereTheSidebarExists() {
        #expect(TVNavigationStyleChoice.choose(.sidebar, supportsSidebar: true) == .store(.sidebar))
        #expect(TVNavigationStyleChoice.choose(.classic, supportsSidebar: true) == .store(.classic))
        #expect(TVNavigationStyleChoice.choose(.sidebar, supportsSidebar: false) == .explainRequirement)
        #expect(TVNavigationStyleChoice.choose(.classic, supportsSidebar: false) == .ignore)
    }

    @Test func sidebarMenuEditorHidesSearchAndMovesAcrossIt() throws {
        var configuration = TVTabBarConfiguration.default
        // 经典顶栏里把搜索挪到了第一页后面。
        while let index = configuration.order.firstIndex(of: .search), index > 1 {
            configuration.move(.search, by: -1)
        }
        #expect(configuration.order.firstIndex(of: .search) == 1)
        #expect(configuration.listedItems(sidebar: false) == configuration.order)

        let listed = configuration.listedItems(sidebar: true)
        #expect(!listed.contains(.search))
        #expect(listed.count == configuration.order.count - 1)
        let first = listed[0]
        let second = listed[1]
        #expect(configuration.canMoveListed(first, by: 1, sidebar: true))
        #expect(!configuration.canMoveListed(first, by: -1, sidebar: true))
        #expect(!configuration.canMoveListed(.search, by: 1, sidebar: true))

        // 侧栏样式下第一页和第二个列出的页之间隔着搜索：按一下下移就换到第二个后面。
        var sidebarMove = configuration
        sidebarMove.moveListed(first, by: 1, sidebar: true)
        #expect(Array(sidebarMove.listedItems(sidebar: true).prefix(2)) == [second, first])
        var back = sidebarMove
        back.moveListed(first, by: -1, sidebar: true)
        #expect(Array(back.listedItems(sidebar: true).prefix(2)) == [first, second])

        // 经典样式下与 move(_:by:) 一样。
        var classicMove = configuration
        classicMove.moveListed(first, by: 1, sidebar: false)
        var plainMove = configuration
        plainMove.move(first, by: 1)
        #expect(classicMove == plainMove)

        // 挪到头不再动。
        let last = try #require(listed.last)
        #expect(!configuration.canMoveListed(last, by: 1, sidebar: true))
        var unchanged = configuration
        unchanged.moveListed(last, by: 1, sidebar: true)
        #expect(unchanged == configuration)
    }
}
