import PrimuseKit
import XCTest
@testable import Primuse

/// 在后台放着歌时各处按「放着歌」安排,停了才按「停了」(`BackgroundPlaybackArrangement`)。用真的扫描、补读标签、刮削、
/// 系统搜索、歌词全文和整理曲库,曲库是空的:只看安排换没换、换了几次(MSG-207)。
@MainActor
final class BackgroundPlaybackArrangementTests: XCTestCase {
    private final class PrivateFolder: FileManager, @unchecked Sendable {
        private let root: URL
        init(root: URL) {
            self.root = root
            super.init()
        }
        override func urls(
            for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask
        ) -> [URL] { [root] }
    }

    /// 接着扫断了的扫描、请系统以后叫醒,各要了几次。重排一次请一次。
    @MainActor
    private final class Asked {
        var resumes = 0
        var wakes = 0
    }

    private func makeArrangement(_ asked: Asked) async throws -> BackgroundPlaybackArrangement {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("background-arrangement-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let suite = root.lastPathComponent
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        // 与 `ScheduledFileMaintenance.lastCompletedKey` 一致(私有常量)。拿掉它,清理旧文件就总是该做的。
        let cleanedKey = "primuse.fileMaintenance.lastCompleted.v1"
        let cleaned = UserDefaults.standard.object(forKey: cleanedKey) as? Date
        UserDefaults.standard.removeObject(forKey: cleanedKey)
        addTeardownBlock { UserDefaults.standard.set(cleaned, forKey: cleanedKey) }

        let library = closingAtTeardown(MusicLibrary(storageDirectory: root.appendingPathComponent("library")))
        await library.whenUsable()
        let sources = SourceManager(sourcesProvider: { [] })
        let scans = finishingAtTeardown(ScanService(
            fileManager: PrivateFolder(root: root), reclaimDiscardedStages: { _, store in store.reclaimDiskLoggingSizes() }
        ))
        let tagReading = stoppingAtTeardown(MetadataBackfillService(
            library: library, sourceManager: sources, storageDirectory: root.appendingPathComponent("tags"),
            artworkStore: MetadataAssetStore(storageDirectory: root.appendingPathComponent("artwork"))
        ))
        let scraper = MusicScraperService(sourceManager: sources, checkpointDirectory: root.appendingPathComponent("scrape"))
        let spotlight = SpotlightIndexService(directory: root.appendingPathComponent("spotlight"))
        let lyricsText = LyricsTextBackfillService(library: library, defaults: defaults, ledger: defaults)
        let maintenance = BackgroundLibraryMaintenanceCoordinator(
            isApplicationInBackground: { true }, isPlaybackActive: { false }
        )
        addTeardownBlock { @MainActor in
            scraper.cancel()
            spotlight.suspendSynchronization()
            lyricsText.stop()
            maintenance.cancel()
        }
        return BackgroundPlaybackArrangement(
            scans: scans, tagReading: tagReading, scraper: scraper, spotlight: spotlight, lyricsText: lyricsText,
            maintenance: maintenance, library: library,
            resumeInterruptedScans: { asked.resumes += 1 }, requestWake: { asked.wakes += 1 }
        )
    }

    /// 播放器这边看到的变化。App 在后台,停多久都不算停稳。
    private func makeSettling() -> PlaybackActivitySettling {
        PlaybackActivitySettling(
            background: AppBackgroundState(isSet: true), grace: .seconds(600),
            system: BackgroundTimeAssertion.System { _, _ in 1 } end: { _ in }
        )
    }

    private func change(
        _ settling: PlaybackActivitySettling, _ arrangement: BackgroundPlaybackArrangement,
        _ steps: [PlaybackActivitySettling.Activity]
    ) {
        for (previous, activity) in zip(steps, steps.dropFirst()) {
            settling.activityChanged(from: previous, to: activity) { arrangement.playbackChanged(isPlaying: $0) }
        }
    }

    /// 离开前台两秒后的场景收尾看到的是「没在放」时做的那些事。
    private func settleTheSceneAsStopped(_ arrangement: BackgroundPlaybackArrangement) {
        arrangement.scans.setBackgroundPlaybackActive(false)
        arrangement.tagReading.setExecutionMode(.background)
        arrangement.spotlight.resumePendingSynchronization(library: arrangement.library)
        arrangement.scraper.runScrapePreparation(
            request: nil, runID: nil, originPlaylistID: nil, songCount: 0,
            read: { () async -> Bool in
                try? await Task.sleep(for: .seconds(60))
                return true
            }, finish: { _ in }
        )
        arrangement.tagReading.startForSceneTransition()
        arrangement.lyricsText.startIfNeeded()
        arrangement.maintenance.sceneDidEnterBackground(library: arrangement.library)
    }

    /// 锁屏的那一下正好在两首之间:场景收尾按「停了」安排,整理的活都起来了。音乐其实没停,下一首放起来就得全换回来,
    /// 不然它们会陪着音乐一直跑到下次打开 App。
    func testTheNextSongUndoesWhatWasArrangedDuringTheGapBeforeIt() async throws {
        let asked = Asked(), arrangement = try await makeArrangement(asked), settling = makeSettling()
        XCTAssertFalse(arrangement.isInForce)
        change(settling, arrangement, [.stopped, .playing])
        XCTAssertTrue(arrangement.isInForce)
        XCTAssertEqual(asked.wakes, 1)

        change(settling, arrangement, [.playing, .stopped])
        XCTAssertTrue(arrangement.isInForce, "a gap is not a stop")
        settleTheSceneAsStopped(arrangement)
        XCTAssertFalse(arrangement.scans.backgroundPlaybackProfileActive)
        XCTAssertEqual(arrangement.tagReading.executionMode, .background)
        XCTAssertFalse(arrangement.spotlight.isSynchronizationSuspended)
        XCTAssertTrue(arrangement.scraper.isScraping)
        XCTAssertTrue(arrangement.lyricsText.isRunning)
        XCTAssertTrue(arrangement.maintenance.hasPendingMaintenance)

        change(settling, arrangement, [.stopped, .playing])
        XCTAssertTrue(arrangement.scans.backgroundPlaybackProfileActive)
        XCTAssertEqual(arrangement.tagReading.executionMode, .backgroundDuringPlayback)
        XCTAssertTrue(arrangement.spotlight.isSynchronizationSuspended)
        XCTAssertFalse(arrangement.scraper.isScraping)
        XCTAssertFalse(arrangement.lyricsText.isRunning)
        XCTAssertFalse(arrangement.maintenance.hasPendingMaintenance)
        XCTAssertTrue(arrangement.isInForce)
        XCTAssertEqual(asked.wakes, 2)
    }

    /// 哪一处单独被换走,下一首也会发现。
    func testAnyOneServiceLeftBehindIsNoticed() async throws {
        let asked = Asked(), arrangement = try await makeArrangement(asked)
        let disturbances: [(String, () -> Void)] = [
            ("scans", { arrangement.scans.setBackgroundPlaybackActive(false) }),
            ("tag reading", { arrangement.tagReading.setExecutionMode(.background) }),
            ("spotlight", { arrangement.spotlight.resumePendingSynchronization(library: arrangement.library) }),
            ("lyrics text", { arrangement.lyricsText.startIfNeeded() }),
            ("maintenance", { arrangement.maintenance.sceneDidEnterBackground(library: arrangement.library) }),
        ]
        arrangement.playbackChanged(isPlaying: true)
        for (name, disturb) in disturbances {
            disturb()
            XCTAssertFalse(arrangement.isInForce, name)
            arrangement.playbackChanged(isPlaying: true)
            XCTAssertTrue(arrangement.isInForce, name)
        }
        XCTAssertEqual(asked.wakes, 1 + disturbances.count)
    }

    /// 一小时换十八首:只在放起来的那一次安排,断了的扫描每换一首试一次。
    func testAnHourOfSongsIsArrangedOnce() async throws {
        let asked = Asked(), arrangement = try await makeArrangement(asked), settling = makeSettling()
        change(settling, arrangement, [.stopped, .playing])
        for song in 1..<18 {
            change(settling, arrangement, song.isMultiple(of: 2)
                ? [.playing, .stopped, .playing]
                : [.playing, .loading, .stopped, .loading, .playing])
            XCTAssertTrue(arrangement.isInForce)
        }
        XCTAssertEqual(asked.wakes, 1)
        XCTAssertEqual(asked.resumes, 18)
    }

    /// 停稳了换成「停了」的安排。场景收尾在它报之前已经换过的,不再来一遍。
    func testAStopIsArrangedOnce() async throws {
        let asked = Asked(), arrangement = try await makeArrangement(asked)
        arrangement.playbackChanged(isPlaying: true)
        arrangement.playbackChanged(isPlaying: false)
        XCTAssertFalse(arrangement.scans.backgroundPlaybackProfileActive)
        XCTAssertEqual(arrangement.tagReading.executionMode, .background)
        XCTAssertFalse(arrangement.spotlight.isSynchronizationSuspended)
        XCTAssertEqual(asked.wakes, 2)

        arrangement.playbackChanged(isPlaying: false)
        XCTAssertEqual(asked.wakes, 2)
        arrangement.spotlight.suspendSynchronization()
    }

    @MainActor
    private final class Playback {
        var isPlaying = false
        var wasInForceBeforeTheNextSong: Bool?
        var isInForceAfterIt: Bool?
    }

    /// 系统给的后台任务在空当里开工,看到的也是「没在放」。扫描还没等完,下一首放起来就换回来,任务做完也不再换走。
    func testABackgroundTaskThatBeganInAGapGivesWayToTheNextSong() async throws {
        let asked = Asked(), arrangement = try await makeArrangement(asked)
        let playback = Playback(), completion = TestBackgroundTaskCompletion()
        arrangement.playbackChanged(isPlaying: true)
        var dependencies = BackgroundProcessingDrain.Dependencies()
        dependencies.isPlaybackActive = { playback.isPlaying }
        dependencies.setBackgroundPlaybackActive = { arrangement.scans.setBackgroundPlaybackActive($0) }
        dependencies.setBackfillMode = { arrangement.tagReading.setExecutionMode($0) }
        dependencies.prepareNonPlaybackWork = {
            arrangement.spotlight.resumePendingSynchronization(library: arrangement.library)
        }
        dependencies.waitForScans = {
            guard !playback.isPlaying else { return }
            playback.wasInForceBeforeTheNextSong = arrangement.isInForce
            playback.isPlaying = true
            arrangement.playbackChanged(isPlaying: true)
            playback.isInForceAfterIt = arrangement.isInForce
        }
        await BackgroundProcessingDrain(completion: completion, dependencies: dependencies).run()
        XCTAssertEqual(playback.wasInForceBeforeTheNextSong, false)
        XCTAssertEqual(playback.isInForceAfterIt, true)
        XCTAssertTrue(arrangement.isInForce)
        XCTAssertEqual(completion.completionResults, [true])
        XCTAssertEqual(asked.wakes, 2)
    }
}
