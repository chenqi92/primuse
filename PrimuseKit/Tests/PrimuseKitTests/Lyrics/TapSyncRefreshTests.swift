import Testing
@testable import PrimuseKit

struct TapSyncRefreshTests {
    typealias Policy = LyricsTapSyncPolicy
    private let active = Policy.Target(lineID: "river", text: "小河向南", timestamp: 10, chosenAt: 5)

    @Test func correctionKeepsTheTapWindowAndItsOriginalStart() {
        let updated = LyricLine(id: "river", timestamp: 10, text: "  小河向北  ", isSynchronized: true)
        let corrected = Policy.target(keeping: active, in: [updated], playbackTime: 9)
        #expect(corrected == Policy.Target(lineID: "river", text: "小河向北", timestamp: 10, chosenAt: 5))
        #expect(Policy.target(keeping: corrected, in: [updated], playbackTime: 22.1) == nil)
        let original = LyricLine(id: "river", timestamp: 10, text: "小河向南", isSynchronized: true)
        #expect(Policy.target(keeping: active, in: [updated, original], playbackTime: 9) == active)
    }

    @Test func invalidatedTapSelectionsFindTheNearestUpcomingLine() {
        let blank = LyricLine(id: "river", timestamp: 10, text: "   ", isSynchronized: true)
        let plain = LyricLine(id: "river", timestamp: 10, text: active.text, isSynchronized: false)
        let shore = LyricLine(id: "shore", timestamp: 15, text: "岸边有花", isSynchronized: true)
        let dawn = LyricLine(id: "dawn", timestamp: 12, text: "天色渐明", isSynchronized: true)
        for invalid in [blank, plain] {
            let result = Policy.target(keeping: active, in: [invalid, shore, dawn], playbackTime: 9)
            #expect(result?.lineID == "dawn")
            #expect(result?.chosenAt == 9)
        }
    }
}
