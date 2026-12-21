import Foundation
import Testing
@testable import PrimuseKit

@Suite("Home wide-canvas arrangement: spans, bands, and overrides")
struct HomeWideArrangementTests {
    @Test("Only landscape regular-width canvases at least 760 points wide use the wide arrangement")
    func wideCanvasDetection() {
        // iPhone Duo 内屏横握、iPad 横屏。
        #expect(HomeWideArrangementPolicy.usesWideArrangement(isRegularWidth: true, isCompactHeight: false, width: 890, height: 640))
        #expect(HomeWideArrangementPolicy.usesWideArrangement(isRegularWidth: true, isCompactHeight: false, width: 1180, height: 820))
        // 内屏竖握、iPad 竖屏、手机横屏、外屏。
        #expect(!HomeWideArrangementPolicy.usesWideArrangement(isRegularWidth: true, isCompactHeight: false, width: 669, height: 800))
        #expect(!HomeWideArrangementPolicy.usesWideArrangement(isRegularWidth: true, isCompactHeight: false, width: 820, height: 1180))
        #expect(!HomeWideArrangementPolicy.usesWideArrangement(isRegularWidth: true, isCompactHeight: true, width: 932, height: 430))
        #expect(!HomeWideArrangementPolicy.usesWideArrangement(isRegularWidth: false, isCompactHeight: false, width: 900, height: 600))
        #expect(!HomeWideArrangementPolicy.usesWideArrangement(isRegularWidth: true, isCompactHeight: false, width: .infinity, height: 600))
    }

    @Test("Explicit block spans win; automatic spans follow the scheme arrangement")
    func spanResolution() {
        for arrangement in HomeWideArrangement.allCases {
            #expect(HomeWideArrangementPolicy.isFullSpan(prefersFullWidth: false, override: .full, arrangement: arrangement))
            #expect(!HomeWideArrangementPolicy.isFullSpan(prefersFullWidth: true, override: .half, arrangement: arrangement))
        }
        #expect(HomeWideArrangementPolicy.isFullSpan(prefersFullWidth: true, override: .automatic, arrangement: .automatic))
        #expect(!HomeWideArrangementPolicy.isFullSpan(prefersFullWidth: false, override: .automatic, arrangement: .automatic))
        #expect(HomeWideArrangementPolicy.isFullSpan(prefersFullWidth: false, override: .automatic, arrangement: .fullWidth))
        #expect(!HomeWideArrangementPolicy.isFullSpan(prefersFullWidth: true, override: .automatic, arrangement: .twoColumns))
    }

    @Test("Horizontally scrolling classic sections prefer a full row; lists, grids, and stats pair up")
    func classicSectionPreferences() {
        #expect(HomeWideArrangementPolicy.prefersFullWidth(.continueListening, style: .carousel))
        #expect(!HomeWideArrangementPolicy.prefersFullWidth(.continueListening, style: .list))
        #expect(!HomeWideArrangementPolicy.prefersFullWidth(.recentlyAdded, style: .grid))
        #expect(HomeWideArrangementPolicy.prefersFullWidth(.radio, style: .list))
        #expect(HomeWideArrangementPolicy.prefersFullWidth(.continueSpaces, style: .list))
        #expect(HomeWideArrangementPolicy.prefersFullWidth(.startListening, style: .grid))
        #expect(HomeWideArrangementPolicy.prefersFullWidth(.startListening, style: .carousel))
        #expect(!HomeWideArrangementPolicy.prefersFullWidth(.stats, style: .carousel))

        var overrides = HomeWideSpanOverrides()
        overrides.setSpan(.half, for: HomeSectionKind.forYou.rawValue)
        #expect(!HomeWideArrangementPolicy.isFullSpan(.forYou, style: .carousel, overrides: overrides, arrangement: .automatic))
        #expect(HomeWideArrangementPolicy.isFullSpan(.topArtists, style: .carousel, overrides: overrides, arrangement: .automatic))
        #expect(!HomeWideArrangementPolicy.isFullSpan(.topArtists, style: .carousel, overrides: overrides, arrangement: .twoColumns))
        #expect(HomeWideArrangementPolicy.isFullSpan(.stats, style: .list, overrides: overrides, arrangement: .fullWidth))
    }

    @Test("Freeform rails prefer a full row; single summary cards and vertical styles take half")
    func freeformBlockPreferences() {
        let rail = HomeFreeformBlock(displayStyle: .horizontalList, source: .dynamicFeed(.recentlyPlayed))
        let list = HomeFreeformBlock(displayStyle: .verticalList, source: .dynamicFeed(.recentlyPlayed))
        let summary = HomeFreeformBlock(
            displayStyle: .collageCard,
            source: .tagValue(field: .decade, value: "1990", granularity: .summaryCard)
        )
        let collageRow = HomeFreeformBlock(
            displayStyle: .collageCard,
            source: .tagValue(field: .decade, value: "1990", granularity: .albums)
        )
        #expect(HomeWideArrangementPolicy.prefersFullWidth(rail))
        #expect(!HomeWideArrangementPolicy.prefersFullWidth(list))
        #expect(!HomeWideArrangementPolicy.prefersFullWidth(summary))
        #expect(HomeWideArrangementPolicy.prefersFullWidth(collageRow))
        #expect(HomeWideArrangementPolicy.prefersFullWidth(HomeFreeformBlock(source: .classicWidget(.continueSpaces))))
        #expect(!HomeWideArrangementPolicy.prefersFullWidth(HomeFreeformBlock(source: .classicWidget(.listeningStats))))
    }

    @Test("A lone half-width block between full rows is promoted to a full row")
    func lonePromotion() {
        #expect(HomeWideArrangementPolicy.resolvedFullSpans([true, false, true]) == [true, true, true])
        #expect(HomeWideArrangementPolicy.resolvedFullSpans([false]) == [true])
        #expect(HomeWideArrangementPolicy.resolvedFullSpans([false, false, true, false]) == [false, false, true, true])
        #expect(HomeWideArrangementPolicy.resolvedFullSpans([]) == [])
    }

    @Test("Full rows stack; half-width runs split into balanced columns and the next row starts below the taller one")
    func bandPlacements() {
        let isFull = [true, false, false, false, true]
        let heights: [Double] = [100, 200, 120, 60, 80]
        let placed = HomeWideArrangementPolicy.placements(isFull: isFull, heights: heights, spacing: 10)
        #expect(placed.count == 5)
        #expect(placed[0] == .init(column: nil, y: 0))
        // 段从 110 开始:200 在左栏,120 在右栏,60 进较矮的右栏(120 + 10 之后)。
        #expect(placed[1] == .init(column: 0, y: 110))
        #expect(placed[2] == .init(column: 1, y: 110))
        #expect(placed[3] == .init(column: 1, y: 240))
        // 左栏到 310,右栏到 300;下一整行从 310 + 10 开始。
        #expect(placed[4] == .init(column: nil, y: 320))
        #expect(HomeWideArrangementPolicy.totalHeight(of: placed, heights: heights) == 400)
    }

    @Test("All-full input behaves like a single column and all-half like the old two-column layout")
    func degenerateArrangements() {
        let single = HomeWideArrangementPolicy.placements(isFull: [true, true], heights: [50, 70], spacing: 24)
        #expect(single.map(\.y) == [0, 74])
        #expect(single.allSatisfy { $0.column == nil })

        let twoColumns = HomeWideArrangementPolicy.placements(isFull: [false, false], heights: [50, 70], spacing: 24)
        #expect(twoColumns.map(\.column) == [0, 1])
        #expect(twoColumns.map(\.y) == [0, 0])
        #expect(HomeWideArrangementPolicy.placements(isFull: [], heights: [], spacing: 24).isEmpty)
    }

    @Test("Classic span overrides keep only changed sections and survive a round trip")
    func overridesRoundTrip() {
        var overrides = HomeWideSpanOverrides()
        #expect(overrides.encoded().isEmpty)
        overrides.setSpan(.half, for: HomeSectionKind.forYou.rawValue)
        overrides.setSpan(.full, for: HomeSectionKind.stats.rawValue)
        overrides.setSpan(.automatic, for: HomeSectionKind.radio.rawValue)
        let decoded = HomeWideSpanOverrides.decode(overrides.encoded())
        #expect(decoded == overrides)
        #expect(decoded.span(for: HomeSectionKind.forYou.rawValue) == .half)
        #expect(decoded.span(for: HomeSectionKind.radio.rawValue) == .automatic)

        overrides.setSpan(.automatic, for: HomeSectionKind.forYou.rawValue)
        overrides.setSpan(.automatic, for: HomeSectionKind.stats.rawValue)
        #expect(overrides.encoded().isEmpty)

        let tolerant = HomeWideSpanOverrides.decode(#"{"forYou":"half","stats":"sideways"}"#)
        #expect(tolerant.span(for: "forYou") == .half)
        #expect(tolerant.span(for: "stats") == .automatic)
        #expect(HomeWideSpanOverrides.decode("not json") == HomeWideSpanOverrides())
    }
}
