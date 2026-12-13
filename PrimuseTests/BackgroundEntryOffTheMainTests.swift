import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// DL9:退到后台那一拍(场景收尾、Spotlight、主屏快捷菜单、定期清理)主线程上不再读盘、读曲库目录。
/// 真机 37 万首:自动上传算「要不要传」(开两回目录、读源清单与留着的各段)卡 3.6 秒,Spotlight 逐张歌单数可见歌数卡 5.7 秒,
/// 定期清理整库走一遍「不许驱逐的封面」卡 8 秒以上,随后进程被系统结束。这里看答案与原来相同、读的那一步都不在主线程上。
@MainActor
final class BackgroundEntryUploadOutlookTests: AutomaticLibraryUploadTestCase {
    override func tearDown() async throws {
        LibrarySnapshotSync.automaticUploadFactsReadOnMainForTesting.withLock { $0 = nil }
        try await super.tearDown()
    }

    /// 从这一刻起记盘上事实读在哪个线程上。
    private func recordFactReads() {
        LibrarySnapshotSync.automaticUploadFactsReadOnMainForTesting.withLock { $0 = [] }
    }

    /// 这个曲库目录到此刻记下的(测试宿主 App 自己的那份不算);`stop` 时停记。
    private func factReads(in storage: URL, stop: Bool = true) -> [Bool] {
        LibrarySnapshotSync.automaticUploadFactsReadOnMainForTesting.withLock { state -> [Bool] in
            defer { if stop { state = nil } }
            return (state ?? []).filter { $0.directory == storage.path }.map(\.onMain)
        }
    }

    /// 原来协调者分三次各自读盘问的三样。
    private func separateAnswers(
        _ sync: LibrarySnapshotSync, forBackgroundGrant: Bool, now: Date
    ) -> LibrarySnapshotSync.AutomaticUploadOutlook {
        let owed = sync.shouldAttemptAutomaticUpload(now: now)
        return .init(
            isOwed: owed,
            isBackgroundGrantFeasible: forBackgroundGrant
                ? sync.shouldAttemptAutomaticUpload(now: now, forBackgroundGrant: true) : owed,
            hasKeptStage: sync.hasMatchingKeptStage()
        )
    }

    private func assertOutlookMatches(_ sync: LibrarySnapshotSync, now: Date, _ step: String) {
        for grant in [true, false] {
            XCTAssertEqual(
                sync.automaticUploadOutlook(forBackgroundGrant: grant, now: now),
                separateAnswers(sync, forBackgroundGrant: grant, now: now), "\(step) grant=\(grant)"
            )
        }
    }

    /// 一次读盘答出的三样与原来三次各自读的相同(要传、传过了、超大曲库普通退后台做不完);协调者用的那条路
    /// (`Environment.live`)只在主线程外读。
    func testTheOutlookMatchesTheSeparateAnswersAndIsReadOffTheMainThread() async throws {
        let songs = Self.fixture(prefix: "dl9o")
        let (library, storage) = try makeLaunchedTwin("dl9o", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let now = Date()

        assertOutlookMatches(sync.base, now: now, "never uploaded")
        XCTAssertTrue(sync.base.automaticUploadOutlook(forBackgroundGrant: true, now: now).isOwed)

        let live = LifecycleSnapshotUploadCoordinator.Environment.live(sync.base)
        recordFactReads()
        let answer = await live.outlook(true)
        await live.noteSkipped("test")
        let reads = factReads(in: storage)
        XCTAssertFalse(reads.isEmpty, "the live outlook read the disk facts")
        XCTAssertFalse(reads.contains(true), "read on the main thread: \(reads)")
        XCTAssertEqual(answer, separateAnswers(sync.base, forBackgroundGrant: true, now: Date()))

        let uploaded = await sync.uploadAutomaticallyIfNeeded(now: now, trigger: "test")
        XCTAssertTrue(uploaded)
        assertOutlookMatches(sync.base, now: now, "uploaded")
        XCTAssertFalse(sync.base.automaticUploadOutlook(forBackgroundGrant: true, now: now).isOwed)

        // A changed library after the cadence, too large for an ordinary background grant.
        _ = library.createPlaylist(name: "Changed", songIDs: [songs[2].id])
        guard case .success = await library.persistNowAndWait() else { return XCTFail("did not persist") }
        _ = forceStages()
        sync.base.automaticUploadTimings = AutomaticUploadTimeBudget.Measurements(
            exportMilliseconds: 20_000, preparationPageMilliseconds: 1_200, preparationFinishMilliseconds: 15_000,
            checkpointMilliseconds: 500, restoreMilliseconds: 100, totalSongs: 250_000, preparationPageSize: 1_000
        )
        let later = now.addingTimeInterval(AutomaticLibraryUploadPolicy.retryInterval + 1)
        resetEvents()
        assertOutlookMatches(sync.base, now: later, "infeasible in background")
        let infeasible = sync.base.automaticUploadOutlook(forBackgroundGrant: true, now: later)
        XCTAssertTrue(infeasible.isOwed)
        XCTAssertFalse(infeasible.isBackgroundGrantFeasible)
        XCTAssertTrue(sync.base.automaticUploadOutlook(forBackgroundGrant: false, now: later).isBackgroundGrantFeasible)
        XCTAssertEqual(events(), ["skipped: background infeasible"], "still logged once")
    }

    /// 场景回调本身(`.background` 当场、场景收尾排上传)一点盘都不在主线程上读;算完照样排上、开始上传。
    func testTheSceneCallbacksReadNothingOnTheMainThreadAndStillUpload() async throws {
        let songs = Self.fixture(prefix: "dl9c")
        let (library, storage) = try makeLaunchedTwin("dl9c", songs: songs)
        let sync = try await prepareSync(for: library, storage: storage)
        let started = UploadStarts()
        var environment = LifecycleSnapshotUploadCoordinator.Environment.live(sync.base)
        environment.upload = { trigger, _ in started.triggers.append(trigger) }
        environment.cancelUpload = { _ in }
        environment.beginBackgroundTime = { _ in LifecycleSnapshotUploadCoordinator.BackgroundTime {} }
        environment.reattachTransfer = {}
        let coordinator = LifecycleSnapshotUploadCoordinator(environment: environment)

        recordFactReads()
        #if os(iOS)
        coordinator.sceneWillSettleInBackground(syncEnabled: true, isPlaybackActive: false)
        XCTAssertTrue(coordinator.holdsBackgroundTime, "held while the outlook is worked out")
        #endif
        coordinator.schedule(
            trigger: "background", after: .zero, syncEnabled: true, hasPendingSmallState: false,
            mayUpload: { true }, persist: { true }
        )
        XCTAssertEqual(factReads(in: storage, stop: false), [], "nothing read while the scene callbacks ran")
        try await waitUntil("the upload started") { started.triggers == ["background"] }
        let reads = factReads(in: storage)
        XCTAssertFalse(reads.isEmpty)
        XCTAssertFalse(reads.contains(true), "read on the main thread: \(reads)")
        withExtendedLifetime(coordinator) {}
    }
}

@MainActor
private final class UploadStarts {
    var triggers: [String] = []
}

@MainActor
final class BackgroundEntryCatalogReadsTests: LibraryReleasedTwinTestCase {
    override func tearDown() async throws {
        MusicLibrary.playlistMemberReadsOnMainForTesting.withLock { $0 = nil }
        MetadataBackfillService.evictionProtectionWalksOnMainForTesting.withLock { $0 = nil }
        try await super.tearDown()
    }

    private func forgetCachedCounts(_ library: MusicLibrary) {
        library.playlistVisibleSummaries.removeAll()
        library.disabledSourcePlaylistCache = nil
    }

    /// `body` 期间这个曲库按 id 读歌单成员所在的源各记一笔「是不是在主线程上」(测试宿主 App 自己的曲库不算)。
    private func memberReads<T>(_ library: MusicLibrary, _ body: () async -> T) async throws -> (value: T, onMain: [Bool]) {
        let catalog = try XCTUnwrap(library.lookupOutsideTheModel?.catalog.path)
        MusicLibrary.playlistMemberReadsOnMainForTesting.withLock { $0 = [] }
        let value = await body()
        let reads = MusicLibrary.playlistMemberReadsOnMainForTesting.withLock { state -> [Bool] in
            defer { state = nil }
            return (state ?? []).filter { $0.catalog == catalog }.map(\.onMain)
        }
        return (value, reads)
    }

    /// 歌单列表(停用源藏起的不列)与每张歌单的可见歌数:主线程外读出的与主线程上 `playlists`、`songCount(forPlaylist:)`
    /// 答的相同(含本机移除过歌之后),读完记进缓存;Spotlight 拍曲库快照时只在主线程外读。
    func testPlaylistsAndTheirCountsAnswerTheSameOffTheMainThread() async throws {
        let songs = Self.fixture(prefix: "dl9p")
        let (library, _) = try makeTwin("dl9p", songs: songs)
        await assertShadowMatches(library, "fixture")
        let inA = songs.filter { $0.sourceID == Self.sourceA }.map(\.id)
        let inB = songs.filter { $0.sourceID == Self.sourceB }.map(\.id)
        let mixed = library.createPlaylist(name: "Mixed", songIDs: Array(inA.prefix(3)) + inB)
        let onlyB = library.createPlaylist(name: "Only B", songIDs: inB)
        let empty = library.createPlaylist(name: "Empty", songIDs: [])
        library.likeSongs(Array(inA.suffix(2)) + [inB[0]])
        let ids = [mixed.id, onlyB.id, empty.id, MusicLibrary.likedSongsPlaylistID]

        forgetCachedCounts(library)
        let listed = try await memberReads(library) { await library.playlistsOffTheMain() }
        let counted = try await memberReads(library) { await library.songCountsOffTheMain(forPlaylists: ids) }
        XCTAssertFalse(listed.onMain.isEmpty, "the hidden playlists were worked out from the catalog")
        XCTAssertFalse(listed.onMain.contains(true))
        XCTAssertFalse(counted.onMain.isEmpty, "the counts were read from the catalog")
        XCTAssertFalse(counted.onMain.contains(true))
        let counts = try XCTUnwrap(counted.value)
        for id in ids { XCTAssertEqual(library.knownSongCount(forPlaylist: id), counts[id], "cached: \(id)") }

        forgetCachedCounts(library)
        XCTAssertEqual(try XCTUnwrap(listed.value).map(\.id), library.playlists.map(\.id))
        XCTAssertFalse(library.playlists.contains { $0.id == onlyB.id }, "only the disabled source: hidden")
        for id in ids { XCTAssertEqual(counts[id], library.songCount(forPlaylist: id), id) }
        XCTAssertEqual(counts[mixed.id], 3)
        XCTAssertEqual(counts[MusicLibrary.likedSongsPlaylistID], 2)
        XCTAssertEqual(counts[empty.id], 0)

        forgetCachedCounts(library)
        let display = try await memberReads(library) {
            for _ in 0..<3 {
                _ = library.playlistsForDisplay
                for id in ids { _ = library.playlistCountForDisplay(id) }
            }
            let deadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < deadline,
                  library.disabledSourcePlaylistCache == nil || ids.contains(where: { library.knownSongCount(forPlaylist: $0) == nil }) {
                try? await Task.sleep(for: .milliseconds(20))
            }
            return library.playlistsForDisplay.map(\.id)
        }
        XCTAssertEqual(display.value, listed.value?.map(\.id))
        XCTAssertFalse(display.onMain.isEmpty)
        XCTAssertFalse(display.onMain.contains(true))
        for id in ids { XCTAssertEqual(library.knownSongCount(forPlaylist: id), counts[id]) }

        // Songs removed on this device: the rows are read off the main thread, the identities are checked on it.
        try library.removeSongsFromThisDevice([try XCTUnwrap(songs.first { $0.id == inA[0] })])
        forgetCachedCounts(library)
        let afterRemoval = try await memberReads(library) { await library.songCountsOffTheMain(forPlaylists: [mixed.id]) }
        XCTAssertFalse(afterRemoval.onMain.contains(true))
        forgetCachedCounts(library)
        XCTAssertEqual(afterRemoval.value?[mixed.id], library.songCount(forPlaylist: mixed.id))
        XCTAssertLessThan(afterRemoval.value?[mixed.id] ?? .max, 3)

        forgetCachedCounts(library)
        let spotlight = try await memberReads(library) { await SpotlightIndexService.productionRecordsForTesting(library: library) }
        XCTAssertFalse(spotlight.onMain.isEmpty, "the Spotlight snapshot read the playlists")
        XCTAssertFalse(spotlight.onMain.contains(true), "Spotlight read the catalog on the main thread")
        let indexed = Set(try XCTUnwrap(spotlight.value).keys.filter { $0.hasPrefix("playlist:") })
        XCTAssertTrue(indexed.contains("playlist:\(mixed.id)"))
        XCTAssertFalse(indexed.contains("playlist:\(onlyB.id)"))
        XCTAssertTrue(indexed.isSubset(of: Set(library.playlists.map { "playlist:\($0.id)" })))
    }

    /// 定期清理问「不许为了腾空间删掉的封面」时整库走的那一遍在主线程外,答案与主线程上走的相同。
    func testScheduledArtworkMaintenanceWalksTheLibraryOffTheMainThread() async throws {
        let songs = Self.fixture(prefix: "dl9a")
        let (library, _) = try makeTwin("dl9a", songs: songs)
        await assertShadowMatches(library, "fixture")
        let state = directory.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let store = MetadataAssetStore(storageDirectory: directory.appendingPathComponent("artwork"))
        let backfill = MetadataBackfillService(
            library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            directFileSourceIDs: { [Self.sourceA] }, storageDirectory: state, artworkStore: store
        )
        defer { backfill.stop() }
        let onTheMain = try XCTUnwrap(backfill.evictionProtectedCoverRefs())
        XCTAssertEqual(onTheMain, ["blue.jpg", "set.jpg"])

        MetadataBackfillService.evictionProtectionWalksOnMainForTesting.withLock { $0 = [] }
        let offTheMain = await MetadataBackfillService.evictionProtectedCoverRefsOffTheMain(
            backfill.makeCatalogSongStream(extraSourceIDs: [Self.sourceA]), directIDs: [Self.sourceA]
        )
        _ = await backfill.performScheduledArtworkMaintenance(maximumArtworkBytes: 1 << 30)
        let catalog = try XCTUnwrap(library.lookupOutsideTheModel?.catalog.path)
        let walks = (MetadataBackfillService.evictionProtectionWalksOnMainForTesting.withLock { $0 } ?? [])
            .filter { $0.catalog == catalog }.map(\.onMain)
        XCTAssertEqual(offTheMain, onTheMain)
        XCTAssertEqual(walks, [false, false], "both walks off the main thread")
    }
}
