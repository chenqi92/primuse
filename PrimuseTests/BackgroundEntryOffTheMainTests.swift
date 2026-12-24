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
        let backfill = stoppingAtTeardown(MetadataBackfillService(
            library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            directFileSourceIDs: { [Self.sourceA] }, storageDirectory: state, artworkStore: store
        ))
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

        // 封面那一步做完就记下:到下一次该清理之前不再重来,后面的步骤接着做。
        let defaults = LibraryMaintenanceDefaults.store, key = "primuse.fileMaintenance.artworkCompleted.v1"
        let saved = defaults.object(forKey: key)
        defer { defaults.set(saved, forKey: key) }
        defaults.removeObject(forKey: key)
        MetadataBackfillService.evictionProtectionWalksOnMainForTesting.withLock { $0 = [] }
        let now = Date()
        for (later, expected) in [(0.0, 1), (3_600, 1), (86_400, 2)] {
            let done = await backfill.performDueArtworkMaintenance(every: 86_400, now: now.addingTimeInterval(later))
            XCTAssertTrue(done)
            let count = (MetadataBackfillService.evictionProtectionWalksOnMainForTesting.withLock { $0 } ?? []).filter { $0.catalog == catalog }.count
            XCTAssertEqual(count, expected, "\(later) s later")
        }
    }

    /// 一次性修复、封面文件没了之后摘引用:整库走的那几趟都在主线程外(二十万首时一趟就是好几秒),结果照旧。
    /// 走着的时候开工先记下,`stop()` 作废它,`waitUntilIdle()` 不为它守着。
    func testRepairsAndLostCoversWalkTheLibraryOffTheMainThread() async throws {
        let defaults = UserDefaults.standard
        let key = "primuse.backfillState.v2026_09_duplicatedArtistCopyCounter"
        let saved = defaults.object(forKey: key)
        defer { defaults.set(saved, forKey: key) }
        let store = MetadataAssetStore(storageDirectory: directory.appendingPathComponent("artwork"))
        store.storeCoverSync(Data("cover".utf8), for: "dl9w-kept")
        let kept = store.expectedCoverFileName(for: "dl9w-kept"), lost = store.expectedCoverFileName(for: "dl9w-lost")
        XCTAssertTrue(store.hasReadableCoverFile(named: kept), "fixture")
        let songs = ["kept": kept, "lost": lost].map { id, cover in
            Song(id: "dl9w-\(id)", title: id, duration: 200, fileFormat: .flac, filePath: "/Music/Covers/\(id).flac",
                 sourceID: Self.sourceA, coverArtFileName: cover)
        }
        let (library, _) = try makeTwin("dl9w", songs: Self.fixture(prefix: "dl9w") + songs)
        await assertShadowMatches(library, "fixture")
        let state = directory.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let catalog = try XCTUnwrap(library.lookupOutsideTheModel?.catalog.path)
        defaults.removeObject(forKey: key)
        MetadataBackfillService.songWalksOnMainForTesting.withLock { $0 = [] }
        defer { MetadataBackfillService.songWalksOnMainForTesting.withLock { $0 = nil } }

        let backfill = stoppingAtTeardown(MetadataBackfillService(
            library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { [Self.sourceA] }, storageDirectory: state, artworkStore: store
        ))
        defer { backfill.stop() }
        XCTAssertNotNil(backfill.oneTimeRepairs.walk)
        XCTAssertFalse(defaults.bool(forKey: key))
        backfill.start()
        XCTAssertTrue(backfill.oneTimeRepairs.startRequested)
        backfill.stop()
        await backfill.waitUntilIdle()
        XCTAssertFalse(backfill.oneTimeRepairs.startRequested)
        while let walk = backfill.oneTimeRepairs.walk { await walk.value }
        XCTAssertTrue(defaults.bool(forKey: key))
        XCTAssertFalse(backfill.isRunning, "the stopped start did not come back")

        await backfill.reopenSongsWithUnreadableCoverFiles()
        XCTAssertNil(library.storedSong(id: "dl9w-lost")?.coverArtFileName)
        XCTAssertEqual(library.storedSong(id: "dl9w-kept")?.coverArtFileName, kept)
        let walks = (MetadataBackfillService.songWalksOnMainForTesting.withLock { $0 } ?? [])
            .filter { $0.catalog == catalog }.map(\.onMain)
        XCTAssertEqual(walks.count, 2, "the repair and taking the lost cover off; looking for lost covers reads one column")
        XCTAssertFalse(walks.contains(true), "walked on the main thread: \(walks)")
    }

    /// 机器热着时不为专辑艺术家把整库走一遍,问的人也不用等;凉下来自己补上。
    func testAHotDeviceIsNotMadeToJudgeTheWholeLibrary() async throws {
        try await assertTheVerdictWaits("dl9h", for: "the device is hot") { gate in { isHot in gate.update { $0.isHot = isHot } } }
    }

    /// 系统把 App 直接在后台启动:没有「进了后台」的通知,启动第一秒来问的也不走;打开 App 时补上一趟。
    func testALaunchInTheBackgroundDoesNotJudgeTheWholeLibrary() async throws {
        let background = AppBackgroundState()
        try await assertTheVerdictWaits("dl9b", for: "the app was launched in the background") { gate in
            LibraryPasses.follow(background, with: gate)
            return { background.set($0) }
        }
    }

    /// `holding` 给出「拦住 / 放开」的开关。
    private func assertTheVerdictWaits(
        _ name: String, for reason: String, holding: (LibraryPassGate) -> (Bool) -> Void
    ) async throws {
        let duet = (0..<4).map { index in
            Song(id: "\(name)-\(index)", title: "Harbor \(index)", albumTitle: "Paper Tides", artistName: "Singer \(index)",
                 duration: 200, fileFormat: .flac, filePath: "/Music/Paper Tides/\(index).flac", sourceID: Self.sourceA)
        }
        let (library, _) = try makeTwin(name, songs: Self.fixture(prefix: "\(name)-other") + duet)
        await assertShadowMatches(library, "fixture")
        let catalog = try XCTUnwrap(library.lookupOutsideTheModel?.catalog.path)
        let backfill = stoppingAtTeardown(MetadataBackfillService(
            library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { [Self.sourceA] }, storageDirectory: directory.appendingPathComponent("state-\(name)"),
            artworkStore: MetadataAssetStore(storageDirectory: directory.appendingPathComponent("artwork"))
        ))
        defer { backfill.stop() }
        let deadline = Date().addingTimeInterval(10)
        while !backfill.maintenance.isReady, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        while let walk = backfill.oneTimeRepairs.walk { await walk.value }
        await library.waitForCatalogMirror()

        MetadataBackfillService.songWalksOnMainForTesting.withLock { $0 = [] }
        defer { MetadataBackfillService.songWalksOnMainForTesting.withLock { $0 = nil } }
        func walks() -> Int {
            (MetadataBackfillService.songWalksOnMainForTesting.withLock { $0 } ?? []).filter { $0.catalog == catalog }.count
        }
        let hold = holding(backfill.passGate)
        hold(true)
        for _ in 0..<3 { await backfill.refreshAlbumArtistVerdictOffMain() }
        XCTAssertEqual(walks(), 0, reason)
        XCTAssertTrue(backfill.albumArtistUnconfirmedIDs.members().isEmpty)
        let turn = try XCTUnwrap(backfill.albumArtistSchedule.turn, "queued once")
        hold(false)
        await turn.value
        XCTAssertGreaterThanOrEqual(walks(), 2)
        XCTAssertTrue(backfill.albumArtistUnconfirmedIDs.members().isSuperset(of: duet.map(\.id)))
        XCTAssertEqual(backfill.passGate.load.running, 0)
        XCTAssertEqual(backfill.passGate.load.waiting, 0)
    }

    /// 专辑艺术家定没定案要把整库走两遍(八十多万首时近一分钟)。依据没变时重新打开 App 不再走;只换了歌词也不走;
    /// 同时来问的只走一趟;专辑信息一变就重判。
    func testAnUnchangedLibraryIsNotJudgedAgainAfterARelaunch() async throws {
        let duet = (0..<4).map { index in
            Song(id: "dl9j-\(index)", title: "Harbor \(index)", albumTitle: "Paper Tides", artistName: "Singer \(index)",
                 duration: 200, fileFormat: .flac, filePath: "/Music/Paper Tides/\(index).flac", sourceID: Self.sourceA)
        }
        let (library, _) = try makeTwin("dl9j", songs: Self.fixture(prefix: "dl9j-other") + duet)
        await assertShadowMatches(library, "fixture")
        let catalog = try XCTUnwrap(library.lookupOutsideTheModel?.catalog.path)
        defer { MetadataBackfillService.songWalksOnMainForTesting.withLock { $0 = nil } }

        /// 新开一个补读服务(相当于重新打开 App),问 `asking` 次,数整库走了几遍。
        func relaunch(_ name: String, asking: Int = 1) async throws -> (walks: Int, unconfirmed: Set<String>) {
            let backfill = stoppingAtTeardown(MetadataBackfillService(
                library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
                backfillableSourceIDs: { [Self.sourceA] }, storageDirectory: directory.appendingPathComponent("state-\(name)"),
                artworkStore: MetadataAssetStore(storageDirectory: directory.appendingPathComponent("artwork"))
            ))
            defer { backfill.stop() }
            let deadline = Date().addingTimeInterval(10)
            while !backfill.maintenance.isReady, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            while let walk = backfill.oneTimeRepairs.walk { await walk.value }
            await library.waitForCatalogMirror()
            MetadataBackfillService.songWalksOnMainForTesting.withLock { $0 = [] }
            let asked = (0..<asking).map { _ in Task { @MainActor in await backfill.refreshAlbumArtistVerdictOffMain() } }
            for task in asked { await task.value }
            let walks = (MetadataBackfillService.songWalksOnMainForTesting.withLock { $0 } ?? []).filter { $0.catalog == catalog }
            return (walks.count, backfill.albumArtistUnconfirmedIDs.members())
        }

        let first = try await relaunch("first", asking: 3)
        XCTAssertEqual(first.walks, 2, "three callers at once share one judgement")
        XCTAssertTrue(first.unconfirmed.isSuperset(of: duet.map(\.id)))
        let second = try await relaunch("second")
        XCTAssertEqual(second.walks, 0, "nothing changed since the first launch")
        XCTAssertEqual(second.unconfirmed, first.unconfirmed)

        var song = try XCTUnwrap(library.storedSong(id: duet[0].id))
        song.lyricsText = "a small boat"
        library.replaceSongs([song])
        let third = try await relaunch("third")
        XCTAssertEqual(third.walks, 0, "the verdict does not read lyrics")

        song.albumTitle = "Quiet Compass"
        library.replaceSongs([song])
        let fourth = try await relaunch("fourth")
        XCTAssertEqual(fourth.walks, 2)
        XCTAssertFalse(fourth.unconfirmed.contains(song.id), "alone in its album now")
        XCTAssertTrue(fourth.unconfirmed.isSuperset(of: duet.dropFirst().map(\.id)))
    }
}

/// 设置里清掉「封面与歌词」之后摘封面引用:二十万首的曲库要写几百批,每批都在主线程上重读、改、写 500 行。这里走真实的那条链路
/// (`clearAll()` 删文件、广播,`MetadataBackfillService` 整库找、按批写),核对结果,核对每两批之间主线程真的空出来过,并量它最长多久应不了声。
/// 平常跑 1,500 首;量大曲库时:
///   TEST_RUNNER_PRIMUSE_HARNESS_SONGS=200000 xcodebuild test … -only-testing:PrimuseTests/CoverCacheClearMainThreadTests
/// 时间只打印(`COVER_CLEAR` 那一行)、不设线:Debug 与模拟器上的数不能当成用户的。
@MainActor
final class CoverCacheClearMainThreadTests: LibraryReleasedTwinTestCase {
    nonisolated private static let idPrefix = "cover-clear-"

    nonisolated private static func hasCachedCover(_ index: Int) -> Bool { index % 10 > 1 }

    /// 每 12 首一张专辑、每 4 张一位艺人。每十首里一首没有封面、一首的封面是音乐源上的文件(清缓存不该动它),其余八首各有一张缓存的封面。
    private static func song(_ index: Int, store: MetadataAssetStore) -> Song {
        let id = "\(idPrefix)\(index)", album = "Album \(index / 12)", artist = "Artist \(index / 48)"
        let sourceCover = index % 10 == 1 ? "/Music/\(artist)/\(album)/cover.jpg" : nil
        return Song(
            id: id, title: "Track \(index)", albumTitle: album, artistName: artist, trackNumber: index % 12 + 1,
            duration: 180 + Double(index % 120), fileFormat: .flac, filePath: "/Music/\(artist)/\(album)/\(index).flac",
            sourceID: sourceA, year: 2001, coverArtFileName: hasCachedCover(index) ? store.expectedCoverFileName(for: id) : sourceCover
        )
    }

    /// 目录里整库的样子。`everythingElse`:除了缓存封面的引用,每一行的全部内容(与先后无关)。
    private struct LibraryPicture: Sendable {
        var songs = 0, cachedCovers = 0, wouldRegroup = 0, everythingElse = 0
    }

    private static func picture(of library: MusicLibrary) async throws -> LibraryPicture {
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)
        return try await Task.detached {
            var picture = LibraryPicture()
            try catalog.forEachSong(.everything) { _, song in
                var bare = song
                if let cover = song.coverArtFileName, MetadataAssetStore.isLocalCoverFileName(cover) {
                    bare.coverArtFileName = nil
                    picture.cachedCovers += 1
                }
                if !MusicLibrary.sharesGroupingInputs(song, bare) || MusicLibrary.changesInferenceInputs(song, bare) {
                    picture.wouldRegroup += 1
                }
                picture.songs += 1
                picture.everythingElse &+= bare.hashValue
                return true
            }
            return picture
        }.value
    }

    /// 每写一批发一次封面失效。发的那一刻往主队列排一件事:主队列先进先出,两批之间让出过主线程,它就赶在下一批前面跑。
    @MainActor
    private final class ClearedBatches {
        let finished = XCTestExpectation(description: "every cached cover reference was taken off")
        private let expected: Int
        private(set) var ids = Set<String>()
        private(set) var sizes: [Int] = []
        /// 每件排上的事跑到时已经写了几批。
        private(set) var batchesSeenByTurns: [Int] = []
        private(set) var firstAt: ContinuousClock.Instant?
        /// 发通知时这一批还没交给目录:目录还没确认的行数,不含这一批。
        private(set) var mostQueuedRows = 0
        /// 交完这一批、让出主线程的那一刻再看一次:含这一批。
        private(set) var mostQueuedRowsAfterABatch = 0

        init(expected: Int) { self.expected = expected }

        func note(_ batch: [String], queuedRows: @escaping @MainActor () -> Int) {
            if firstAt == nil { firstAt = .now }
            ids.formUnion(batch)
            sizes.append(batch.count)
            mostQueuedRows = max(mostQueuedRows, queuedRows())
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.mostQueuedRowsAfterABatch = max(self.mostQueuedRowsAfterABatch, queuedRows())
                    self.batchesSeenByTurns.append(self.sizes.count)
                    if self.ids.count == self.expected { self.finished.fulfill() }
                }
            }
        }
    }

    /// 主线程上每 5 ms 应一声的定时器:两声之间隔了多久,主线程就有多久应不了别的事。
    @MainActor
    private final class MainThreadGaps {
        private(set) var gaps: [(endedAt: ContinuousClock.Instant, milliseconds: Double)] = []
        private var last = ContinuousClock.now
        private let timer = DispatchSource.makeTimerSource(queue: .main)

        init() {
            timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .nanoseconds(0))
            timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.answer() } }
            timer.activate()
        }

        private func answer() {
            let now = ContinuousClock.now
            gaps.append((now, CoverCacheClearMainThreadTests.milliseconds(from: last, to: now)))
            last = now
        }

        func stop() { timer.cancel() }
    }

    nonisolated private static func milliseconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Double {
        Double((end - start) / .microseconds(1)) / 1_000
    }

    /// 250 ms 起是 Instruments 记成 microhang 的长度。
    private static func summary(_ gaps: [Double]) -> String {
        let hangs = gaps.filter { $0 >= 250 }
        return "over100ms=\(gaps.filter { $0 >= 100 }.count) over250ms=\(hangs.count) over500ms=\(gaps.filter { $0 >= 500 }.count) "
            + "over250msTotal=\(Int(hangs.reduce(0, +)))ms longest=\(Int(gaps.max() ?? 0))ms"
    }

    func testClearingTheCoverCacheTakesReferencesOffInBatchesThatFreeTheMainThread() async throws {
        let count = min(500_000, max(1_500, Int(ProcessInfo.processInfo.environment["PRIMUSE_HARNESS_SONGS"] ?? "") ?? 1_500))
        let store = MetadataAssetStore(storageDirectory: directory.appendingPathComponent("covers", isDirectory: true))
        let library = makeLibrary()
        await library.waitForCatalogMirror()
        let host = try XCTUnwrap(library.catalogHost)
        // 与扫描入库同一个入口,专辑与艺人的 id 由 App 自己算:手写的行缺这些 id 时,摘封面会走重新分组那条更重的路,量到的不是用户的情形。
        for start in stride(from: 0, to: count, by: 2_000) {
            let rows = (start..<min(count, start + 2_000)).map { Self.song($0, store: store) }
            let prepared = await library.prepareIncomingSongsOffMain(rows)
            library.addSongs(prepared, affectedSourceIDs: [Self.sourceA], mergeServerCatalogRows: false, indexMaintenance: .deferredIncremental)
            _ = await host.catchUpWithQueuedWrites()
        }
        // 同一张图在盘上是一份内容加每首各一个小指针文件:第一首走真实的写入口,其余复制它的指针文件(逐首写一遍,曲库大时光准备就很久)。
        let covered = (0..<count).filter(Self.hasCachedCover).map { "\(Self.idPrefix)\($0)" }
        try await Task.detached {
            func pointer(_ id: String) -> URL { store.artworkDirectoryURL.appendingPathComponent(store.expectedCoverFileName(for: id)) }
            store.storeCoverSync(Data("cover".utf8), for: covered[0])
            let first = pointer(covered[0])
            for id in covered.dropFirst() { try FileManager.default.copyItem(at: first, to: pointer(id)) }
        }.value
        // 没有可补读的源:摘完引用之后重新开工的补读什么也不读,量到的只有清理本身。
        let backfill = stoppingAtTeardown(MetadataBackfillService(
            library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            storageDirectory: directory.appendingPathComponent("backfill", isDirectory: true), artworkStore: store
        ))
        defer { backfill.stop() }
        while let walk = backfill.oneTimeRepairs.walk { await walk.value }
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        await host.mirror.waitForLocalizedIndexVerificationForTesting()
        let expected = covered.count
        let before = try await Self.picture(of: library)
        XCTAssertEqual(before.songs, count, "fixture")
        XCTAssertEqual(before.cachedCovers, expected, "fixture")
        XCTAssertEqual(before.wouldRegroup, 0, "fixture: taking a cover off must not regroup")

        let cleared = ClearedBatches(expected: expected)
        let observer = NotificationCenter.default.addObserver(forName: .primuseArtworkDidInvalidate, object: nil, queue: nil) { note in
            let ids = (note.userInfo?["songIDs"] as? [String]) ?? []
            guard ids.first?.hasPrefix(Self.idPrefix) == true else { return }
            MainActor.assumeIsolated { cleared.note(ids, queuedRows: { host.pendingWrites.pendingCount }) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let responses = MainThreadGaps()
        defer { responses.stop() }
        // 先占住主线程 300 ms:定时器量不出这一段,后面「没有卡」就什么也证明不了。
        let blocked = ContinuousClock.now
        while ContinuousClock.now - blocked < .milliseconds(300) {}
        while responses.gaps.isEmpty, ContinuousClock.now - blocked < .seconds(5) { await Task.yield() }
        XCTAssertGreaterThanOrEqual(responses.gaps.first?.milliseconds ?? 0, 300, "the timer sees a blocked main thread")

        let commitsBefore = host.mirror.statistics.committedWriteChunks
        let started = ContinuousClock.now
        await store.clearAll()
        let filesGone = ContinuousClock.now
        await fulfillment(of: [cleared.finished], timeout: 60 + Double(count) / 100)
        let finished = ContinuousClock.now
        responses.stop()
        await library.waitForCatalogMirror()
        let written = await host.pendingWrites.waitUntilAcknowledged(through: host.pendingWrites.lastSequence, timeout: .seconds(900))
        XCTAssertTrue(written, "the catalog took every write")
        let caughtUp = ContinuousClock.now

        XCTAssertEqual(cleared.ids.count, expected)
        XCTAssertEqual(cleared.sizes.reduce(0, +), expected, "each row was written once")
        XCTAssertGreaterThan(cleared.sizes.count, 1, "more than one batch")
        XCTAssertEqual(cleared.batchesSeenByTurns, cleared.sizes.indices.map { $0 + 1 }, "the main thread was free between batches")
        XCTAssertLessThanOrEqual(cleared.mostQueuedRowsAfterABatch, LibraryScale.importBatchSize, "the run waited for the catalog instead of queuing the whole library")
        XCTAssertLessThanOrEqual(cleared.mostQueuedRows, LibraryScale.importBatchSize)
        let after = try await Self.picture(of: library)
        XCTAssertEqual(after.cachedCovers, 0)
        XCTAssertEqual(after.songs, before.songs)
        XCTAssertEqual(after.everythingElse, before.everythingElse, "nothing but the cached cover references changed")

        let firstBatch = cleared.firstAt ?? finished
        let measured = responses.gaps.filter { $0.endedAt > started }
        let looking = measured.filter { $0.endedAt <= firstBatch }.map(\.milliseconds)
        let writing = measured.filter { $0.endedAt > firstBatch }.map(\.milliseconds)
        let line = "COVER_CLEAR songs=\(count) covers=\(expected) batches=\(cleared.sizes.count) "
            + "deleteFiles=\(Int(Self.milliseconds(from: started, to: filesGone)))ms "
            + "findRows=\(Int(Self.milliseconds(from: filesGone, to: firstBatch)))ms "
            + "writeRows=\(Int(Self.milliseconds(from: firstBatch, to: finished)))ms "
            + "catalogCaughtUp=\(Int(Self.milliseconds(from: finished, to: caughtUp)))ms mostQueuedRows=\(cleared.mostQueuedRows) "
            + "mainThreadBeforeWriting[\(Self.summary(looking))] mainThreadWhileWriting[\(Self.summary(writing))] "
            + "untilWritten=\(Int(Self.milliseconds(from: firstBatch, to: caughtUp)))ms mostQueuedRowsAfterABatch=\(cleared.mostQueuedRowsAfterABatch) "
            + "catalogCommits=\(host.mirror.statistics.committedWriteChunks - commitsBefore)"
        plog(line)
        print(line)
    }
}

/// 整库改写一批一批交给目录:目录写得慢、一时写不进去、再也写不进去、调用方取消时,排着的行都有上限,没写的行下次还找得到。
@MainActor
final class PacedCatalogRewriteTests: LibraryReleasedTwinTestCase {
    private static let count = 3_500
    nonisolated private static let idPrefix = "paced-"

    /// 目录每次要落一笔写入之前问它。只管从 `holdNextWrite` / `failNextWrites` 起的写入,准备曲库的那些照常。
    private final class Writer: @unchecked Sendable {
        private let condition = NSCondition()
        private var held = false
        private var failures: [Error] = []

        /// 从现在起的写入停在落盘之前,直到 `resume`。
        func holdNextWrite() { condition.withLock { held = true } }

        /// 接下来几笔写入依次以这些错误失败。
        func failNextWrites(with errors: [Error]) { condition.withLock { failures = errors } }

        func resume() {
            condition.withLock {
                held = false
                condition.broadcast()
            }
        }

        var failuresLeft: Int { condition.withLock { failures.count } }

        func beforeWriting() throws {
            let failure = condition.withLock { () -> Error? in
                while held { condition.wait() }
                return failures.isEmpty ? nil : failures.removeFirst()
            }
            if let failure { throw failure }
        }
    }

    /// 一次取很多行的按 id 读(这一批歌),各在哪个线程上跑的。测试宿主 App 自己的零散读取不算。
    private final class RowReads: @unchecked Sendable {
        private let lock = NSLock()
        private var onMain = 0, elsewhere = 0

        func note(_ sql: String) {
            guard sql.utf8.lazy.filter({ $0 == UInt8(ascii: "?") }).count >= 100 else { return }
            lock.withLock { if Thread.isMainThread { onMain += 1 } else { elsewhere += 1 } }
        }

        func reset() { lock.withLock { (onMain, elsewhere) = (0, 0) } }
        var counts: (onMain: Int, elsewhere: Int) { lock.withLock { (onMain, elsewhere) } }
    }

    /// 这一趟此刻交出去的和还排着的。
    @MainActor
    private final class Progress {
        let reachedTheLimit = XCTestExpectation(description: "the rewrite stopped handing rows over")
        var handedOver: [String] = []
        /// 每次停下来等目录时,还没写进去的行数。
        var queuedAtWaits: [Int] = []
        var readsAtFirstWait: (onMain: Int, elsewhere: Int)?
    }

    private let writer = Writer()
    private let reads = RowReads()
    private var observer: NSObjectProtocol?

    override func setUp() async throws {
        try await super.setUp()
        let writer = writer, reads = reads
        LibraryCatalogHost.authoritativeWriteHookForTesting = { try writer.beforeWriting() }
        LibraryCatalog.setSlowStatementLog(LibraryCatalogSlowStatementLog(threshold: 0) { connection, _, sql in
            if connection == "by-id" { reads.note(sql) }
        })
    }

    override func tearDown() async throws {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        MetadataBackfillService.catalogWriteWaitsForTesting = nil
        LibraryCatalogHost.authoritativeWriteHookForTesting = nil
        LibraryCatalog.setSlowStatementLog(nil)
        try await super.tearDown()
    }

    nonisolated private static func withoutCover(_ song: Song) -> Song? {
        guard song.id.hasPrefix(idPrefix), song.coverArtFileName != nil else { return nil }
        var copy = song
        copy.coverArtFileName = nil
        return copy
    }

    private func makeBackfill(_ library: MusicLibrary, folder: String) async -> MetadataBackfillService {
        let backfill = stoppingAtTeardown(MetadataBackfillService(
            library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            storageDirectory: directory.appendingPathComponent(folder, isDirectory: true)
        ))
        while let walk = backfill.oneTimeRepairs.walk { await walk.value }
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        return backfill
    }

    /// 与扫描入库同一个入口放进去 3,500 首,每首都带封面引用。
    private func makeFilledLibrary() async throws -> (library: MusicLibrary, backfill: MetadataBackfillService) {
        let library = makeLibrary()
        await library.waitForCatalogMirror()
        let host = try XCTUnwrap(library.catalogHost)
        for start in stride(from: 0, to: Self.count, by: 2_000) {
            let rows = (start..<min(Self.count, start + 2_000)).map { index in
                Song(id: "\(Self.idPrefix)\(index)", title: "Track \(index)", albumTitle: "Album \(index / 12)", artistName: "Artist \(index / 48)",
                     trackNumber: index % 12 + 1, duration: 180, fileFormat: .flac, filePath: "/Music/\(index / 12)/\(index).flac",
                     sourceID: Self.sourceA, coverArtFileName: "/Music/\(index / 12)/cover.jpg")
            }
            let prepared = await library.prepareIncomingSongsOffMain(rows)
            library.addSongs(prepared, affectedSourceIDs: [Self.sourceA], mergeServerCatalogRows: false, indexMaintenance: .deferredIncremental)
            let caughtUp = await host.catchUpWithQueuedWrites()
            XCTAssertTrue(caughtUp, "fixture")
        }
        let backfill = await makeBackfill(library, folder: "backfill")
        let withCovers = try await storedCovers(library)
        XCTAssertEqual(withCovers, Self.count, "fixture")
        guard case .success = await library.persistNowAndWait() else { throw CocoaError(.fileWriteUnknown) }
        return (library, backfill)
    }

    /// 目录文件里(不算还排着的)还带封面引用的歌数。
    private func storedCovers(_ library: MusicLibrary) async throws -> Int {
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)
        return try await Task.detached {
            var covers = 0
            try catalog.forEachSong(.everything) { _, song in
                if song.coverArtFileName != nil { covers += 1 }
                return true
            }
            return covers
        }.value
    }

    /// 开始改写。`progress.reachedTheLimit` 在它第一次停下来等目录时完成。
    private func startRewrite(
        _ library: MusicLibrary, _ backfill: MetadataBackfillService, _ progress: Progress
    ) throws -> Task<(ids: Set<String>, complete: Bool), Never> {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = NotificationCenter.default.addObserver(forName: .primuseArtworkDidInvalidate, object: nil, queue: nil) { note in
            let ids = (note.userInfo?["songIDs"] as? [String]) ?? []
            guard ids.first?.hasPrefix(Self.idPrefix) == true else { return }
            MainActor.assumeIsolated { progress.handedOver += ids }
        }
        reads.reset()
        let reads = reads, writer = writer
        // 中途失败也先放开写入(登记得晚的先做):停住的那一笔不走,补读放不掉、曲库也关不上。
        addTeardownBlock { writer.resume() }
        MetadataBackfillService.catalogWriteWaitsForTesting = { queued in
            progress.queuedAtWaits.append(queued)
            guard progress.readsAtFirstWait == nil else { return }
            progress.readsAtFirstWait = reads.counts
            progress.reachedTheLimit.fulfill()
        }
        let stream = try XCTUnwrap(backfill.makeCatalogSongStream())
        return Task { await backfill.replaceMatchingSongsInCatalog(using: stream) { Self.withoutCover($0) } }
    }

    /// 目录停着不写:交到上限就不再交,主线程照常;这期间改的、删的都留着,放开之后写完。
    func testAPausedCatalogStopsTheHandOverAtTheLimitAndKeepsLaterEditsAndDeletions() async throws {
        let (library, backfill) = try await makeFilledLibrary()
        let progress = Progress()
        writer.holdNextWrite()
        let rewrite = try startRewrite(library, backfill, progress)
        await fulfillment(of: [progress.reachedTheLimit], timeout: 60)

        XCTAssertEqual(progress.handedOver.count, LibraryScale.importBatchSize, "handed over up to the limit, then waited")
        XCTAssertEqual(progress.queuedAtWaits, [LibraryScale.importBatchSize])
        XCTAssertEqual(progress.readsAtFirstWait?.onMain, 0, "the batches' rows were read off the main thread")
        XCTAssertGreaterThan(progress.readsAtFirstWait?.elsewhere ?? 0, 0, "the reads were seen")

        // 还没轮到的行里,一首改了歌词引用,一首删了。
        let handed = Set(progress.handedOver)
        let waiting = (0..<Self.count).map { "\(Self.idPrefix)\($0)" }.filter { !handed.contains($0) }
        let editedID = try XCTUnwrap(waiting.first), deletedID = try XCTUnwrap(waiting.last)
        var edited = try XCTUnwrap(library.song(id: editedID))
        edited.lyricsFileName = "kept.lrc"
        library.replaceSongs([edited])
        library.deleteSongs([try XCTUnwrap(library.song(id: deletedID))])
        XCTAssertEqual(progress.handedOver.count, LibraryScale.importBatchSize, "nothing more was handed over meanwhile")

        writer.resume()
        let result = await rewrite.value
        XCTAssertTrue(result.complete)
        XCTAssertEqual(result.ids.count, Self.count - 1, "every row but the deleted one")
        XCTAssertEqual(progress.handedOver.count, Self.count - 1, "each row was written once")
        // 这一趟的上限,加上中间改的、删的那两首。
        XCTAssertLessThanOrEqual(progress.queuedAtWaits.max() ?? 0, LibraryScale.importBatchSize + 2)
        await library.waitForCatalogMirror()
        let covers = try await storedCovers(library)
        XCTAssertEqual(covers, 0)
        let kept = try XCTUnwrap(library.song(id: editedID))
        XCTAssertEqual(kept.lyricsFileName, "kept.lrc", "an edit made during the run was overwritten")
        XCTAssertNil(kept.coverArtFileName)
        XCTAssertNil(library.song(id: deletedID), "a song deleted during the run came back")
    }

    /// 一时写不进去(磁盘忙):目录自己退避重试,这边接着等,写进去了再往下交,一首不少。
    func testATransientWriteFailureIsWaitedOut() async throws {
        let (library, backfill) = try await makeFilledLibrary()
        let progress = Progress()
        writer.failNextWrites(with: [LibraryCatalogWriteFailure.makeTransientErrorForTesting()])
        let result = try await startRewrite(library, backfill, progress).value
        XCTAssertEqual(writer.failuresLeft, 0, "the write failed once")
        XCTAssertTrue(result.complete)
        XCTAssertEqual(result.ids.count, Self.count)
        XCTAssertEqual(progress.handedOver.count, Self.count, "each row was written once")
        XCTAssertFalse(progress.queuedAtWaits.isEmpty)
        XCTAssertLessThanOrEqual(progress.queuedAtWaits.max() ?? 0, LibraryScale.importBatchSize)
        XCTAssertEqual(library.catalogHost?.mirror.statistics.failures, 0)
        let covers = try await storedCovers(library)
        XCTAssertEqual(covers, 0)
    }

    /// 目录再也写不进去:不再等、不再交,也不说做完了;没写的行原样留着,重新打开曲库再走一次就写完。
    func testAFailedCatalogEndsTheRunAndTheNextLaunchFinishesIt() async throws {
        let (library, backfill) = try await makeFilledLibrary()
        let progress = Progress()
        writer.holdNextWrite()
        let rewrite = try startRewrite(library, backfill, progress)
        await fulfillment(of: [progress.reachedTheLimit], timeout: 60)
        writer.failNextWrites(with: [CocoaError(.fileWriteUnknown)])
        writer.resume()
        let result = await rewrite.value
        XCTAssertFalse(result.complete, "the catalog never took the rows")
        XCTAssertEqual(progress.handedOver.count, LibraryScale.importBatchSize, "nothing was handed to a catalog that stopped writing")
        XCTAssertEqual(library.catalogHost?.mirror.statistics.failures, 1)
        XCTAssertEqual(library.catalogHost?.pendingWrites.pendingCount, 0, "nothing is kept in memory for it")

        await closeCatalog(of: library)
        libraries.removeAll { $0 === library }
        let reopened = makeLibrary()
        await reopened.whenUsable()
        await reopened.waitForCatalogMirror()
        let left = try await storedCovers(reopened)
        XCTAssertEqual(left, Self.count, "no row was written halfway")
        let again = Progress()
        let secondBackfill = await makeBackfill(reopened, folder: "backfill-again")
        let second = try await startRewrite(reopened, secondBackfill, again).value
        XCTAssertTrue(second.complete)
        XCTAssertEqual(second.ids.count, Self.count)
        let covers = try await storedCovers(reopened)
        XCTAssertEqual(covers, 0)
    }

    /// 等目录的时候取消:不再往下交;已经交出去的照常写完,剩下的下次还找得到。
    func testACancelledRunHandsNothingMoreOverAndCanBeRunAgain() async throws {
        let (library, backfill) = try await makeFilledLibrary()
        let progress = Progress()
        writer.holdNextWrite()
        let rewrite = try startRewrite(library, backfill, progress)
        await fulfillment(of: [progress.reachedTheLimit], timeout: 60)
        rewrite.cancel()
        writer.resume()
        let result = await rewrite.value
        XCTAssertFalse(result.complete)
        XCTAssertEqual(result.ids, Set(progress.handedOver))
        XCTAssertEqual(progress.handedOver.count, LibraryScale.importBatchSize, "nothing was handed over after the cancel")
        await library.waitForCatalogMirror()
        let left = try await storedCovers(library)
        XCTAssertEqual(left, Self.count - LibraryScale.importBatchSize, "what was handed over is written, the rest is untouched")

        let again = Progress()
        let second = try await startRewrite(library, backfill, again).value
        XCTAssertTrue(second.complete)
        XCTAssertEqual(second.ids.count, Self.count - LibraryScale.importBatchSize)
        let covers = try await storedCovers(library)
        XCTAssertEqual(covers, 0)
    }

    /// 扫描交来的写入积压着(这里让目录停着不写):界面、智能歌单、Siri 在主线程上最多等一小会儿,只等一次;
    /// 专辑菜单、按 id 认歌一点也不等。放开之后照常写完。
    func testReadersOnTheMainThreadDoNotWaitForAStalledCatalog() async throws {
        let (library, _) = try await makeFilledLibrary()
        let host = try XCTUnwrap(library.catalogHost)
        let album = try XCTUnwrap(library.song(id: "\(Self.idPrefix)0")?.albumID.flatMap { library.visibleAlbum(id: $0) })
        let categories = library.automaticReleaseCategories(for: album)
        writer.holdNextWrite()
        addTeardownBlock { [writer] in writer.resume() }
        var edited = try XCTUnwrap(library.song(id: "\(Self.idPrefix)10"))
        edited.lyricsFileName = "queued.lrc"
        library.replaceSongs([edited])
        XCTAssertGreaterThan(host.pendingWrites.pendingCount, 0, "fixture: the edit is still queued")

        let started = ContinuousClock.now
        XCTAssertFalse(host.flushAuthoritativeWritesBriefly(), "the write is held, so the wait ran out")
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(200))
        let later = ContinuousClock.now
        for _ in 0..<50 { XCTAssertFalse(host.flushAuthoritativeWritesBriefly()) }
        XCTAssertEqual(library.automaticReleaseCategories(for: album), categories)
        let asked = [(edited.id, edited.title), ("another-device", "No Such Track")].map {
            SongIdentity(songID: $0.0, title: $0.1, artistName: nil, duration: 1, cloudAccountID: nil, filePath: "")
        }
        XCTAssertEqual(SmartPlaylistEngine.resolveAIIdentities(asked, in: library).map(\.lyricsFileName), ["queued.lrc"])
        XCTAssertLessThan(ContinuousClock.now - later, .seconds(2), "a reader waited for the held write")

        writer.resume()
        let caughtUp = await host.catchUpWithQueuedWrites()
        XCTAssertTrue(caughtUp)
        await library.waitForCatalogMirror()
        XCTAssertTrue(host.flushAuthoritativeWritesBriefly(), "nothing is queued any more")
        XCTAssertEqual(try host.mirror.caughtUpCatalog?.song(id: edited.id)?.lyricsFileName, "queued.lrc")
    }

    /// 按标题、路径找别的设备歌单里的歌:还在路上的改动算在内,与写进目录之后找到的一样。
    func testIdentityCandidatesIncludeTheQueuedWrites() throws {
        let catalog = try LibraryCatalog(path: directory.appendingPathComponent("candidates.sqlite").path)
        defer { catalog.close() }
        func song(_ id: String, _ title: String) -> Song {
            Song(id: id, title: title, artistName: "Singer", duration: 180, fileFormat: .flac,
                 filePath: "/Music/\(id).flac", sourceID: Self.sourceA)
        }
        _ = try catalog.apply(upserts: [song("kept", "Harbour"), song("edited", "Harbour"), song("gone", "Harbour"), song("old", "Harbour")])
        let pending = LibraryPendingSongWrites()
        let lookup = LibraryCatalogSongLookup(catalog: catalog, pendingWrites: pending, rowCache: LibraryRowCache())
        func found(titles: Set<String> = [], paths: Set<String> = []) throws -> [String] {
            try XCTUnwrap(try lookup.identityCandidates(titles: titles, paths: paths)).songs.map(\.id)
        }
        XCTAssertEqual(try found(titles: ["Harbour"]), ["kept", "edited", "gone", "old"])

        pending.record(upserts: [song("edited", "Lantern"), song("new", "Harbour")], deletingIDs: ["gone"])
        pending.record(upserts: [], renaming: ["old": "moved"]) { $0 == "old" }
        XCTAssertGreaterThan(pending.pendingCount, 0)
        XCTAssertEqual(try found(titles: ["Harbour"]), ["kept", "moved", "new"])
        XCTAssertEqual(try found(titles: ["Lantern"]), ["edited"])
        XCTAssertEqual(try found(paths: ["/Music/new.flac", "/Music/gone.flac"]), ["new"])
        XCTAssertNil(try lookup.identityCandidates(titles: ["Harbour"], paths: [], limit: 2), "too many to match against")
    }
}
