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
}
