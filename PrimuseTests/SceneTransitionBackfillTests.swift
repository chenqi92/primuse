import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 进后台或在后台播放状态变化时,场景切换调用 `startForSceneTransition()`:直接基于曲库目录检查待补读任务,无需整库内存模型。
@MainActor
final class SceneTransitionBackfillTests: LibraryReleasedTwinTestCase {
    func testStartingBackfillOnASceneTransitionRunsCleanlyFromCatalog() async throws {
        let prefix = "scene-backfill"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix))
        let state = directory.appendingPathComponent("\(prefix)-state")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let backfill = stoppingAtTeardown(MetadataBackfillService(
            library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { [Self.sourceA] }, storageDirectory: state
        ))
        defer { backfill.stop() }

        let before = try await releaseForReal(library)
        XCTAssertTrue(backfill.hasPendingWork, "a fresh queue has work to look at")
        backfill.startForSceneTransition()
        backfill.startForSceneTransition()
        try await Task.sleep(for: .milliseconds(300))
        assertNoLoadAndNoArrayRead(library, since: before, "backfill start on a scene transition")
        XCTAssertTrue(library.isUsable)
    }
}
