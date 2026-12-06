import Testing
@testable import PrimuseKit

@Suite("Home face staging")
struct HomeFaceStagingPolicyTests {
    @Test("Without measured positions every section is built at once")
    func noRecordBuildsEverything() {
        #expect(HomeFaceStagingPolicy.plan(tops: [nil, nil, nil], viewportBottom: 800).deferred.isEmpty)
        #expect(HomeFaceStagingPolicy.plan(tops: [], viewportBottom: 800) == .buildsEverything)
    }

    @Test("Sections starting at or below the bottom of the first screen wait, top to bottom")
    func belowTheFoldWaits() {
        let plan = HomeFaceStagingPolicy.plan(tops: [0, 300, 790, 800, 1400, 1100], viewportBottom: 800)
        #expect(plan.deferred == [3, 5, 4])
    }

    @Test("Scrolled down: everything above and on the screen is built, nothing above waits")
    func scrolledDownBuildsAbove() {
        // 恢复到 1500，视口 700：下沿 2200。
        let plan = HomeFaceStagingPolicy.plan(tops: [0, 400, 900, 1600, 2100, 2300, 2900], viewportBottom: 2200)
        #expect(plan.deferred == [5, 6])
    }

    @Test("Unmeasured sections are built at once wherever they are")
    func unknownIsImmediate() {
        let plan = HomeFaceStagingPolicy.plan(tops: [0, nil, 1200, nil, 900], viewportBottom: 800)
        #expect(plan.deferred == [4, 2])
    }

    @Test("Equal tops keep the section order")
    func tiesKeepOrder() {
        // 两栏排布时左右两块的上沿可能一样。
        let plan = HomeFaceStagingPolicy.plan(tops: [0, 1000, 1000, 900], viewportBottom: 800)
        #expect(plan.deferred == [3, 1, 2])
    }

    @Test("A broken viewport or position never hides a section")
    func nonFiniteInputs() {
        #expect(HomeFaceStagingPolicy.plan(tops: [0, 2000], viewportBottom: .infinity) == .buildsEverything)
        #expect(HomeFaceStagingPolicy.plan(tops: [0, .nan, .infinity], viewportBottom: 800).deferred.isEmpty)
    }

    @Test("A placeholder that shows up on screen is built at once, even during the switch")
    func visiblePlaceholderBuilds() {
        #expect(HomeFaceStagingPolicy.buildsOnApproach(distanceBelowViewport: 0, viewportHeight: 700, isPastTransition: false))
        #expect(HomeFaceStagingPolicy.buildsOnApproach(distanceBelowViewport: -40, viewportHeight: 700, isPastTransition: false))
    }

    @Test("Approaching placeholders are built ahead only after the switch has settled")
    func approachingPlaceholder() {
        #expect(!HomeFaceStagingPolicy.buildsOnApproach(distanceBelowViewport: 200, viewportHeight: 700, isPastTransition: false))
        #expect(HomeFaceStagingPolicy.buildsOnApproach(distanceBelowViewport: 200, viewportHeight: 700, isPastTransition: true))
        #expect(HomeFaceStagingPolicy.buildsOnApproach(distanceBelowViewport: 350, viewportHeight: 700, isPastTransition: true))
        #expect(!HomeFaceStagingPolicy.buildsOnApproach(distanceBelowViewport: 351, viewportHeight: 700, isPastTransition: true))
        #expect(!HomeFaceStagingPolicy.buildsOnApproach(distanceBelowViewport: 100, viewportHeight: 0, isPastTransition: true))
        #expect(!HomeFaceStagingPolicy.buildsOnApproach(distanceBelowViewport: .nan, viewportHeight: 700, isPastTransition: true))
    }
}
