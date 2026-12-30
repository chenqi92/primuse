import XCTest
@testable import Primuse

/// 首页换面时只停还在等的刷新，后台已经在算的整库重算留着跑完，算的是哪一份签名也留着。
@MainActor
final class HomeRefreshCoordinatorTests: XCTestCase {
    private func signature() -> HomeView.HomeSnapshotSignature {
        HomeView.HomeSnapshotSignature(
            libraryRevision: 3, playlistRevision: 1, historyRevision: 2,
            visibleSongCount: 10, visibleAlbumCount: 2, visibleArtistCount: 1,
            recentSongIDs: [], dayStamp: 20_261_205, localeIdentifier: "zh_CN", timeZoneIdentifier: "Asia/Shanghai",
            quickAccess: "", favoritesRevision: 0, showsRecommendations: true
        )
    }

    private func pendingTask() -> Task<Void, Never> {
        Task { try? await Task.sleep(for: .seconds(60)) }
    }

    func testTitleCollapseDoesNotRepublishEveryIntermediateCanvasHeight() {
        let portrait = CGSize(width: 393, height: 740)
        XCTAssertEqual(HomeCanvasMeasurement.update(from: .zero, to: portrait, coalescesHeight: true), .immediate)
        for dy in 1...52 {
            let next = CGSize(width: 393, height: 740 + dy)
            XCTAssertEqual(HomeCanvasMeasurement.update(from: portrait, to: next, coalescesHeight: true), .afterMotion)
        }
        XCTAssertEqual(HomeCanvasMeasurement.update(from: portrait, to: portrait, coalescesHeight: true), .unchanged)
        for next in [CGSize(width: 740, height: 393), CGSize(width: 393, height: 480), CGSize(width: 380, height: 740)] {
            XCTAssertEqual(HomeCanvasMeasurement.update(from: portrait, to: next, coalescesHeight: true), .immediate)
        }
        XCTAssertEqual(HomeCanvasMeasurement.update(from: portrait, to: CGSize(width: 393, height: 752),
                                                   coalescesHeight: false), .immediate)
    }

    func testOverviewPullObservesOnlyThresholdCrossings() {
        let distances: [Double] = [-8, 0, 31, 63.9, 64, 71, 92, 64, 63, 40, 0]
        let counts = [false, true].map { enabled in
            let samples = distances.map { HomePullToOverviewState.observedDistance($0, enabled: enabled) }
            return zip(samples, samples.dropFirst()).filter { $0 != $1 }.count
        }
        XCTAssertEqual(counts, [0, 2])
        XCTAssertEqual(HomePullToOverviewState.observedDistance(.infinity, enabled: true), 0)
    }

    func testFaceSwitchKeepsRunningLibraryWork() {
        let coordinator = HomeRefreshCoordinator()
        let debounce = pendingTask()
        let playlist = pendingTask()
        let highlights = pendingTask()
        let recommendations = pendingTask()
        coordinator.debounceTask = debounce
        coordinator.playlistRefreshTask = playlist
        coordinator.libraryHighlightsTask = highlights
        coordinator.recommendationTask = recommendations
        coordinator.pendingSignature = signature()

        coordinator.cancelPendingRefreshes()

        XCTAssertTrue(debounce.isCancelled)
        XCTAssertTrue(playlist.isCancelled)
        XCTAssertNil(coordinator.debounceTask)
        XCTAssertNil(coordinator.playlistRefreshTask)
        XCTAssertFalse(highlights.isCancelled)
        XCTAssertFalse(recommendations.isCancelled)
        XCTAssertNotNil(coordinator.libraryHighlightsTask)
        XCTAssertNotNil(coordinator.recommendationTask)
        XCTAssertEqual(coordinator.pendingSignature, signature())
        highlights.cancel()
        recommendations.cancel()
    }

    func testLeavingTheHomePageStillCancelsEverything() {
        let coordinator = HomeRefreshCoordinator()
        let highlights = pendingTask()
        coordinator.libraryHighlightsTask = highlights
        coordinator.pendingSignature = signature()

        coordinator.cancelAll()

        XCTAssertTrue(highlights.isCancelled)
        XCTAssertNil(coordinator.libraryHighlightsTask)
        XCTAssertNil(coordinator.pendingSignature)
    }

    func testGoingBackToAFaceRestoresWhereItWasLeft() {
        let coordinator = HomeRefreshCoordinator()
        let overview = HomeScrollPage(face: "overview")
        let music = HomeScrollPage(face: "music")
        coordinator.scrollY = 900
        coordinator.rememberScroll(on: overview)
        XCTAssertEqual(coordinator.scrollStart(on: music, comingFrom: overview), 0)
        coordinator.scrollY = 300
        coordinator.rememberScroll(on: music)
        XCTAssertEqual(coordinator.scrollStart(on: overview, comingFrom: music), 900)
        XCTAssertEqual(coordinator.scrollStart(on: music, comingFrom: overview), 300)
    }

    /// 记着的位置只对量它的那一套排版有用：换了排版从顶上开始，换回来也是。
    func testAnotherLayoutStartsAtTheTopAndForgetsTheOldPositions() {
        let coordinator = HomeRefreshCoordinator()
        let classic = HomeScrollPage(face: "overview")
        let evening = HomeScrollPage(face: "overview", scheme: "evening")
        coordinator.scrollY = 1_400
        coordinator.rememberScroll(on: evening)
        // 换页那一次重画读的是新排版自己的键，读不到自由排版留下的位置。
        XCTAssertNil(coordinator.scrollOffsets[classic.key])
        XCTAssertEqual(coordinator.scrollStart(on: classic, comingFrom: evening), 0)
        XCTAssertTrue(coordinator.scrollOffsets.isEmpty)
        coordinator.scrollY = 700
        coordinator.rememberScroll(on: classic)
        XCTAssertEqual(coordinator.scrollStart(on: evening, comingFrom: classic), 0)
        XCTAssertEqual(coordinator.scrollStart(on: classic, comingFrom: evening), 0)
    }
}
