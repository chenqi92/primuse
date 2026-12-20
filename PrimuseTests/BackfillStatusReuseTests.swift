import Foundation
import AVFAudio
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class BackfillStatusReuseTests: XCTestCase {
    func testLargeLibraryReusesCountsAndInvalidatesAfterSongOrSourceChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        let songs = (0..<32_032).map { Song(id: "count-\($0)", title: "Track", fileFormat: .m4a,
            filePath: "/Music/Album\($0 / 50)/\($0).m4a", sourceID: "count-source") }
        library.addSongs(songs)
        var sources: Set<String> = ["count-source"]
        let backfill = MetadataBackfillService(library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { sources }, bareOnlySourceIDs: { sources }, storageDirectory: root.appendingPathComponent("state"))
        defer { backfill.stop() }
        let firstStart = Date()
        await backfill.refreshStatusSnapshotOffMain()
        let firstTime = Date().timeIntervalSince(firstStart)
        XCTAssertEqual(backfill.remainingCount(forSource: "count-source"), songs.count)
        let computations = backfill.remainingCountsComputationCount
        let reuseStart = Date()
        async let first: Void = backfill.refreshStatusSnapshotOffMain()
        async let second: Void = backfill.refreshStatusSnapshotOffMain()
        _ = await (first, second)
        backfill.refreshStatusSnapshot()
        XCTAssertEqual(backfill.remainingCountsComputationCount, computations)
        print("BACKFILL_STATUS_32032 first=\(firstTime)s reuse3=\(Date().timeIntervalSince(reuseStart))s")
        var changed = songs[0]
        changed.title = "Updated title"
        library.replaceSongs([changed])
        async let changedFirst: Void = backfill.refreshStatusSnapshotOffMain()
        async let changedSecond: Void = backfill.refreshStatusSnapshotOffMain()
        _ = await (changedFirst, changedSecond)
        XCTAssertEqual(backfill.remainingCountsComputationCount, computations + 1)
        XCTAssertEqual(backfill.statusDisplayItems(forSource: "count-source").first { $0.songID == changed.id }?.title, "Updated title")
        sources = []
        await backfill.refreshStatusSnapshotOffMain()
        XCTAssertEqual(backfill.remainingCount(forSource: "count-source"), 0)
        XCTAssertTrue(backfill.statusDisplayItems(forSource: "count-source").isEmpty)
        sources = ["count-source"]
        await backfill.refreshStatusSnapshotOffMain()
        XCTAssertEqual(backfill.remainingCount(forSource: "count-source"), songs.count)
    }
    /// 起补读的路上不在主线程上数剩余(设备上 5.5 万首时每回到前台,`start()` 在主线程上把整座曲库从目录里流一遍、
    /// 卡 0.3–0.6 s):`start()` 在后台执行器上对账、对完再进来;回到前台接着前台意图的那两步只读算好的数,
    /// 没有意图时当场接着走。
    func testStartPathsCountTheRemainingRowsOffTheMainActor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        let songs = (0..<2_000).map { Song(id: "start-count-\($0)", title: "Track", fileFormat: .m4a,
            filePath: "/Music/Album\($0 / 50)/\($0).m4a", sourceID: "count-source") }
        library.addSongs(songs)
        let backfill = MetadataBackfillService(library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { ["count-source"] }, bareOnlySourceIDs: { ["count-source"] },
            storageDirectory: root.appendingPathComponent("state"))
        defer { backfill.stop() }
        let onMainBefore = backfill.mainActorRemainingCountsComputationCount
        XCTAssertTrue(backfill.hasPendingWork)
        // 场景结算、系统唤醒排下一次唤醒时问的「要不要网络」:队列脏着也不在主线程上数(6c 单元 2c,设备上退到后台
        // 约三秒时主线程卡 0.4–1 s 的那一次)。
        _ = backfill.backgroundWakeRequiresNetworkConnectivity
        XCTAssertEqual(backfill.mainActorRemainingCountsComputationCount, onMainBefore)

        backfill.start()
        let deadline = Date().addingTimeInterval(10)
        while backfill.remainingCountsComputationCount == 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(backfill.remainingCountsComputationCount, 0, "start() had the remaining rows counted")
        backfill.stop()
        XCTAssertEqual(backfill.mainActorRemainingCountsComputationCount, onMainBefore,
                       "start() counted off the main actor")

        final class Decision { var ran = false }
        let decision = Decision()
        backfill.whenRemainingCountsAreCurrentForForegroundIntent {
            decision.ran = !backfill.resumeUserInitiatedIfNeeded() && !backfill.resumeAutomaticForegroundIfNeeded()
        }
        XCTAssertTrue(decision.ran, "no foreground intent: the decision runs at once")
        XCTAssertEqual(backfill.mainActorRemainingCountsComputationCount, onMainBefore,
                       "resuming a foreground intent reads the counted numbers only")
    }

    /// `start()` 每次触发至多数一次剩余,数完只走不再数的那一条路。数的时候输入变了(可补读的源换了),这一轮
    /// 不落地:快照里一首不剩就这一次不开工、队列保持脏着,也不接着再数;快照里还有没读的就照样开工。
    func testACountedStartWhoseCountDoesNotLandDoesNotCountAgain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        let songs = (0..<30_000).map { Song(id: "landing-\($0)", title: "Track", fileFormat: .m4a,
            filePath: "/Music/Album\($0 / 50)/\($0).m4a", sourceID: "count-source") }
        library.addSongs(songs)
        var sources: Set<String> = []
        let backfill = MetadataBackfillService(library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { sources }, bareOnlySourceIDs: { ["count-source"] },
            storageDirectory: root.appendingPathComponent("state"))
        defer { backfill.stop() }
        let onMainBefore = backfill.mainActorRemainingCountsComputationCount
        func countOnce(changing change: () -> Void) async throws -> Int {
            let before = backfill.remainingCountsComputationCount
            backfill.start()
            let deadline = Date().addingTimeInterval(20)
            while backfill.remainingCountsComputationCount == before, Date() < deadline {
                try await Task.sleep(for: .milliseconds(1))
            }
            change()   // 数到一半,输入变了
            return before
        }

        // 数的时候没有可补读的源(快照里一首不剩),数到一半源来了:这一次不开工,不再数。
        let first = try await countOnce { sources = ["count-source"] }
        await backfill.waitUntilIdle()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(backfill.remainingCountsComputationCount, first + 1, "one count for this start, no second one")
        XCTAssertFalse(backfill.isRunning, "the start was skipped")
        XCTAssertTrue(backfill.hasPendingWork, "the queue is left dirty for the next trigger")

        // 快照里有没读的,数到一半又多了一个源:没落地,照样开工,同样只数一次。
        let second = try await countOnce { sources = ["count-source", "another-source"] }
        let started = Date().addingTimeInterval(10)
        while !backfill.isRunning, Date() < started { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(backfill.isRunning, "the snapshot still had work: the worker starts")
        XCTAssertEqual(backfill.remainingCountsComputationCount, second + 1)
        backfill.stop()
        XCTAssertEqual(backfill.mainActorRemainingCountsComputationCount, onMainBefore)
    }

    /// 回到前台时有前台意图而剩余数要重数:数完才作决定。数的这一会儿里场景离开了前台,这个决定就作废 ——
    /// 不接着读、不把档位改回标准(后台那一路已经定了自己的)。还在前台就照常决定。
    func testAForegroundDecisionThatLandsAfterTheSceneLeftIsDropped() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        library.addSongs((0..<2_000).map { Song(id: "intent-\($0)", title: "Track", fileFormat: .m4a,
            filePath: "/Music/Album\($0 / 50)/\($0).m4a", sourceID: "count-source") })
        let backfill = MetadataBackfillService(library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { ["count-source"] }, bareOnlySourceIDs: { ["count-source"] },
            storageDirectory: root.appendingPathComponent("state"))
        defer { backfill.stop() }
        @MainActor final class Scene { var isActive = true }
        let scene = Scene()
        backfill.foregroundIsActive = { scene.isActive }
        // 用户点了这个源的读取(前台意图),随后工作线程停下(场景切换之类),意图还在。
        _ = backfill.startUserInitiated(sourceID: "count-source")
        backfill.stop()
        let onMainAfterUserStart = backfill.mainActorRemainingCountsComputationCount
        XCTAssertEqual(backfill.userInitiatedSourceID, "count-source")
        XCTAssertEqual(backfill.executionMode, .userInitiated)
        final class Decision { var ran = 0 }
        let decision = Decision()
        // 等数的那个任务本身结束(决定已作完或已作废),不按时间猜:机器很忙时数完到回主线程作决定可能远超百毫秒。
        func decide() -> Task<Void, Never>? {
            backfill.whenRemainingCountsAreCurrentForForegroundIntent {
                decision.ran += 1
                if !backfill.resumeUserInitiatedIfNeeded(), !backfill.resumeAutomaticForegroundIfNeeded() {
                    backfill.setExecutionMode(.standard)
                }
                backfill.stop()
            }
        }

        // 曲库变了(剩余数要重数),场景在数完之前离开了前台。
        library.addSongs([Song(id: "intent-new", title: "New", fileFormat: .m4a, filePath: "/Music/new.m4a",
                               sourceID: "count-source")])
        await library.waitForPendingIndex()
        var before = backfill.remainingCountsComputationCount
        let leavingCount = decide()
        let leaving = try XCTUnwrap(leavingCount, "the count has to be redone first")
        XCTAssertEqual(decision.ran, 0, "the decision waits for the count")
        scene.isActive = false
        await leaving.value
        XCTAssertGreaterThan(backfill.remainingCountsComputationCount, before)
        XCTAssertEqual(decision.ran, 0, "the scene left the foreground: nothing is resumed")
        XCTAssertEqual(backfill.executionMode, .userInitiated, "and the mode is not set back to standard")
        XCTAssertEqual(backfill.userInitiatedSourceID, "count-source")

        // 同样要重数,这回数完时还在前台:照常决定。
        scene.isActive = true
        library.addSongs([Song(id: "intent-newer", title: "Newer", fileFormat: .m4a, filePath: "/Music/newer.m4a",
                               sourceID: "count-source")])
        await library.waitForPendingIndex()
        before = backfill.remainingCountsComputationCount
        let stayingCount = decide()
        let staying = try XCTUnwrap(stayingCount, "the count has to be redone first")
        await staying.value
        XCTAssertGreaterThan(backfill.remainingCountsComputationCount, before)
        XCTAssertEqual(decision.ran, 1, "still in the foreground: the decision runs once the count landed")
        XCTAssertEqual(backfill.mainActorRemainingCountsComputationCount, onMainAfterUserStart,
                       "after the user's own start nothing counts on the main actor")
    }
}
