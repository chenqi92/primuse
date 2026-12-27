import Foundation
import PrimuseKit
import UIKit
import XCTest
@testable import Primuse

/// #645:整个音乐源、一个文件夹、一张专辑的「重新读取文件标签」。用真的 MP3 读:读好的行合在一起写曲库,用户改过的内容和自己选的
/// 封面留着;插进来的专辑先读、只读一遍,大批的停着也不拦着它;没有 Wi-Fi、音乐源连不上时停下来等,不算失败;退出再打开接着读,
/// 每次只打开一小会儿也往前走;和自动补读分着用读取位,谁也不会一直等着。
@MainActor
final class TagRereadBatchTests: LibraryReadyCatalogFixture {
    private static let sourceID = "tag-reread-nas"
    private static let cellarID = "tag-reread-cellar"

    private struct Setup {
        let songs: [Song]
        let library: MusicLibrary
        let manager: SourceManager
        let connector: TagFixtureConnector
        let state: URL
    }

    /// `count` 个 MP3:文件里的歌名是「New n」,曲库里还是「Old n」。`adjust` 改曲库里的行,返回要放进文件的内嵌图片。
    private func makeSetup(
        _ name: String, count: Int, adjust: (Int, inout Song) -> Data? = { _, _ in nil }
    ) async throws -> Setup {
        let source = MusicSource(id: Self.sourceID, name: "Attic NAS", type: .smb)
        let (songs, connector) = try makeFiles(name, count: count, sourceID: source.id, adjust: adjust)
        let library = makeLibrary()
        library.addSongs(songs, affectedSourceIDs: [source.id])
        await assertShadowMatches(library, name)
        let state = directory.appendingPathComponent("\(name)-state", isDirectory: true)
        return Setup(
            songs: songs, library: library,
            manager: SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector }),
            connector: connector, state: state
        )
    }

    private func makeFiles(
        _ name: String, count: Int, sourceID: String, adjust: (Int, inout Song) -> Data?
    ) throws -> ([Song], TagFixtureConnector) {
        let root = directory.appendingPathComponent("\(name)-files", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var songs: [Song] = []
        for index in 0..<count {
            let file = String(format: "%03d.mp3", index)
            var song = Song(
                id: "\(name)-\(file)", title: "Old \(index)", albumTitle: "Tide", artistName: "Lin", duration: 2,
                fileFormat: .mp3, filePath: "/\(file)", sourceID: sourceID
            )
            let picture = adjust(index, &song)
            let data = Self.mp3(title: "New \(index)", picture: picture)
            song.fileSize = Int64(data.count)
            try data.write(to: root.appendingPathComponent(file))
            songs.append(song)
        }
        return (songs, TagFixtureConnector(sourceID: sourceID, root: root))
    }

    private func makeService(
        _ setup: Setup, bareOnly: Set<String> = [], isPlaying: @escaping () -> Bool = { false },
        isLoading: @escaping (String) -> Bool = { _ in false }
    ) async throws -> MetadataBackfillService {
        let service = stoppingAtTeardown(MetadataBackfillService(
            library: setup.library, sourceManager: setup.manager,
            backfillableSourceIDs: { [Self.sourceID, Self.cellarID] }, bareOnlySourceIDs: { bareOnly },
            playbackIsActive: isPlaying, playbackIsLoadingFromSource: isLoading, storageDirectory: setup.state
        ))
        service.automaticWorkIsAllowed = { false }
        service.foregroundIsActive = { true }
        service.tagRereadNetworkIsBlocked = { false }
        try await waitUntil("the ledger is attached") { service.maintenance.isReady }
        return service
    }

    private func wholeSource(_ setup: Setup, _ service: MetadataBackfillService) async throws -> TagRereadOrder {
        let listed = await setup.library.tagRereadSelection(
            in: .source, sourceID: Self.sourceID, journal: service.tagRereadJournal
        )
        let selection = try XCTUnwrap(listed)
        XCTAssertEqual(selection.tally.readable, setup.songs.count)
        XCTAssertEqual(selection.ids.count, setup.songs.count)
        XCTAssertNotNil(selection.ids.pages, "a long list is kept in a file, not in memory")
        return TagRereadOrder(sourceID: Self.sourceID, origin: "source", ids: selection.ids)
    }

    private func batch(_ service: MetadataBackfillService) -> MetadataTagRereadQueue? {
        service.userTagReread(forSource: Self.sourceID)
    }

    private func finish(_ service: MetadataBackfillService, _ step: String) async throws -> MetadataTagRereadQueue {
        try await waitUntil(step, timeout: .seconds(90)) { batch(service)?.phase == .finished }
        XCTAssertFalse(service.batchRereadingSourceIDs.contains(Self.sourceID), "\(step): the source is free again")
        return try XCTUnwrap(batch(service))
    }

    private func album(_ songs: some Collection<Song>, _ origin: String = "album:tide") -> TagRereadOrder {
        TagRereadOrder(sourceID: Self.sourceID, origin: origin, ids: .memory(songs.map(\.id)))
    }

    /// 读到第 `count` 首,后面排上了的也都卡在门口了:从这一刻起没有哪一首才刚要开读。
    private func waitUntilHeld(
        _ service: MetadataBackfillService, _ setup: Setup, after count: Int, line: UInt = #line
    ) async throws {
        try await waitUntil("\(count) songs are read", timeout: .seconds(60), line: line) { batch(service)?.processed == count }
        let start = ContinuousClock.now
        while await setup.connector.held < (service.batchSchedulers[Self.sourceID]?.inFlightCount ?? 0),
              start.duration(to: .now) < .seconds(10) { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// 退到后台,随后 App 没了:这个服务不再读,也不再写盘。留着它直到测试结束 —— 放掉它会顺手删掉名单文件,
    /// 真的被系统结束时不会。
    private func leaveAndEnd(_ service: MetadataBackfillService) async throws -> TagRereadRecord {
        service.applyUserTagRereadScenePhase(.background)
        try await waitUntil("what was read is written") { service.unwrittenTagRereadSongIDs.isEmpty }
        await service.tagRereadJournal.waitUntilIdle()
        let saved = await service.tagRereadJournal.load()
        let runner = service.userTagRereadTasks[Self.sourceID]
        service.userTagRereads[Self.sourceID]?.suspend()
        runner?.cancel()
        await runner?.value
        await service.tagRereadJournal.waitUntilIdle()
        return try XCTUnwrap(saved.first)
    }

    private func titles(_ setup: Setup) -> [String] {
        setup.songs.map { setup.library.storedSong(id: $0.id)?.title ?? "missing" }
    }

    private func newTitles(_ range: Range<Int>) -> [String] { range.map { "New \($0)" } }

    /// ID3v2.3 的歌名和(有的话)内嵌图片,后面一百帧 128 kbps 的 MP3。
    static func mp3(title: String, picture: Data?) -> Data {
        var frames = Data()
        func append(_ id: String, _ parts: [Data]) {
            let count = parts.reduce(0) { $0 + $1.count }
            frames.append(contentsOf: id.utf8)
            frames.append(contentsOf: [24, 16, 8, 0].map { UInt8((count >> $0) & 0xFF) })
            frames.append(contentsOf: [0, 0] as [UInt8])
            for part in parts { frames.append(part) }
        }
        append("TIT2", [Data([0]), Data(title.utf8)])
        if let picture { append("APIC", [Data([0]), Data("image/jpeg".utf8), Data([0, 3, 0]), picture]) }
        var data = Data([0x49, 0x44, 0x33, 3, 0, 0])
        data.append(contentsOf: [21, 14, 7, 0].map { UInt8((frames.count >> $0) & 0x7F) })
        data.append(frames)
        var audio = Data([0xFF, 0xFB, 0x90, 0x64])
        audio.append(Data(count: 413))
        for _ in 0..<100 { data.append(audio) }
        return data
    }

    private static func jpeg(_ color: UIColor) -> Data? {
        UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).jpegData(withCompressionQuality: 0.8) { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
    }

    // MARK: -

    func testALargeBatchIsWrittenTogetherAndKeepsWhatTheUserChose() async throws {
        let picked = "selected-" + String(repeating: "ab", count: 32) + ".jpg"
        let setup = try await makeSetup("large", count: 120) { index, song in
            switch index {
            case 0:
                song.title = "Mine"
                song.userMetadataEditedAt = Date(timeIntervalSince1970: 1_700_000_000)
            case 1:
                song.coverArtFileName = picked
                return Self.jpeg(.red)
            case 2:
                song.coverArtFileName = "/cover.jpg"
                return Self.jpeg(.blue)
            default: break
            }
            return nil
        }
        let service = try await makeService(setup)
        var writes: [Set<String>] = []
        service.tagReadsPublishedHandler = { writes.append($0) }
        let everything = try await wholeSource(setup, service)
        XCTAssertTrue(service.enqueueTagReread(everything))

        let result = try await finish(service, "every song is read")
        XCTAssertEqual(result.total, 120)
        XCTAssertEqual(result.completed, 120)
        XCTAssertEqual(titles(setup), ["Mine"] + newTitles(1..<120))
        XCTAssertEqual(setup.library.storedSong(id: setup.songs[1].id)?.coverArtFileName, picked, "a cover the user picked stays")
        let embedded = setup.library.storedSong(id: setup.songs[2].id)?.coverArtFileName
        XCTAssertNotEqual(embedded, "/cover.jpg", "the picture inside the file replaces the folder's")
        XCTAssertEqual(StoredArtworkOrigin.resolve(embedded), .embedded)
        XCTAssertEqual(writes.reduce(into: Set<String>()) { $0.formUnion($1) }, Set(setup.songs.map(\.id)))
        XCTAssertLessThanOrEqual(writes.count, 4, "rows are written together, not one song at a time")
    }

    func testAnAlbumTappedMeanwhileIsReadFirstAndOnlyOnce() async throws {
        let setup = try await makeSetup("ahead", count: 130)
        let service = try await makeService(setup)
        var writes: [Set<String>] = []
        service.tagReadsPublishedHandler = { writes.append($0) }
        let everything = try await wholeSource(setup, service)
        await setup.connector.hold(after: 10)
        XCTAssertTrue(service.enqueueTagReread(everything))
        try await waitUntilHeld(service, setup, after: 10)
        let again = try await wholeSource(setup, service)
        XCTAssertFalse(service.enqueueTagReread(again), "the same place is not started twice")
        XCTAssertEqual(batch(service)?.total, 130)

        let songs = setup.songs.suffix(3)
        XCTAssertTrue(service.enqueueTagReread(album(songs)))
        XCTAssertEqual(batch(service)?.total, 133)
        await setup.connector.hold(after: nil)
        let result = try await finish(service, "the album and the rest are read")
        let first = try XCTUnwrap(writes.first)
        XCTAssertTrue(first.isSuperset(of: songs.map(\.id)), "the album is read and shown before the rest")
        XCTAssertLessThan(first.count, 48, "the part that was being read does not have to be finished first")
        XCTAssertEqual(result.total, 130, "the album's songs are not read again with the source")
        XCTAssertEqual(result.completed, 130)
        XCTAssertEqual(titles(setup), newTitles(0..<130))
    }

    /// 用户暂停了整个源,或者它在等 Wi-Fi:点一张专辑照样马上读,读完大批的还停在原处。
    func testAnAlbumIsReadWhileTheLargeBatchStaysPausedOrKeepsWaiting() async throws {
        let setup = try await makeSetup("album", count: 130)
        let service = try await makeService(setup)
        let everything = try await wholeSource(setup, service)
        XCTAssertTrue(service.enqueueTagReread(everything))
        service.pauseUserTagReread(sourceID: Self.sourceID)

        XCTAssertTrue(service.enqueueTagReread(album(setup.songs[100..<103])))
        try await waitUntil("the album is read, the rest is paused again") {
            batch(service)?.phase == .paused && batch(service)?.completed == 3
        }
        try await waitUntil("the source is free") { !service.batchRereadingSourceIDs.contains(Self.sourceID) }
        XCTAssertEqual(Array(titles(setup)[100..<103]), newTitles(100..<103))
        XCTAssertEqual(titles(setup).filter { $0.hasPrefix("New") }.count, 3, "nothing else was read")
        await service.tagRereadJournal.waitUntilIdle()
        let saved = await service.tagRereadJournal.load()
        XCTAssertEqual(saved.first?.isPaused, true, "it stays paused after a relaunch too")
        XCTAssertEqual(saved.first?.parts.map(\.origin), ["source"])

        service.tagRereadNetworkIsBlocked = { true }
        service.resumeUserTagReread(sourceID: Self.sourceID)
        try await waitUntil("it waits for Wi-Fi") { service.tagRereadHolds[Self.sourceID] == .waitingForWiFi }
        XCTAssertTrue(service.enqueueTagReread(album(setup.songs[110..<112], "album:dune")))
        try await waitUntil("the second album does not wait for Wi-Fi", timeout: .seconds(4)) { batch(service)?.completed == 5 }
        try await waitUntil("the rest waits again") { service.tagRereadHolds[Self.sourceID] == .waitingForWiFi }
        XCTAssertEqual(Array(titles(setup)[110..<112]), newTitles(110..<112))
        XCTAssertEqual(batch(service)?.phase, .running)

        service.tagRereadNetworkIsBlocked = { false }
        let result = try await finish(service, "the rest is read on Wi-Fi")
        XCTAssertEqual(result.total, 130)
        XCTAssertEqual(result.completed, 130)
        XCTAssertEqual(titles(setup), newTitles(0..<130))
    }

    /// 每次只打开一小会儿:读完一段(48 首)之前就退了,下次也接着往后读,不从头来,也不会自己停下。
    func testOpeningTheAppForAMomentStillMovesForward() async throws {
        let setup = try await makeSetup("brief", count: 130)
        var service = try await makeService(setup)
        let everything = try await wholeSource(setup, service)
        await setup.connector.hold(after: 20)
        XCTAssertTrue(service.enqueueTagReread(everything))
        var ended: [MetadataBackfillService] = []
        for launch in 1...3 {
            let read = launch * 20
            try await waitUntilHeld(service, setup, after: read)
            let saved = try await leaveAndEnd(service)
            XCTAssertEqual(saved.completed, read, "launch \(launch): what was read is recorded, not only whole parts")
            XCTAssertEqual(saved.remaining, 130 - read)
            XCTAssertFalse(saved.isReading)
            XCTAssertEqual(saved.abruptEnds, 0)
            XCTAssertEqual(titles(setup).filter { $0.hasPrefix("New") }.count, read)

            await setup.connector.hold(after: launch == 3 ? nil : read + 20)
            ended.append(service)
            service = try await makeService(setup)
            await service.restoreTagRereads()
            XCTAssertEqual(batch(service)?.phase, .running, "launch \(launch + 1) goes on by itself")
            XCTAssertEqual(batch(service)?.total, 130)
        }
        let result = try await finish(service, "the rest is read")
        XCTAssertEqual(result.total, 130)
        XCTAssertEqual(result.completed, 130)
        XCTAssertEqual(titles(setup), newTitles(0..<130))
        for service in ended { service.cancelUserTagReread(sourceID: Self.sourceID) }
    }

    func testAPausedBatchStaysPausedAfterRelaunchAndReadsOnlyTheRest() async throws {
        let setup = try await makeSetup("paused", count: 130)
        await setup.connector.hold(after: 60)
        let first = try await makeService(setup)
        let everything = try await wholeSource(setup, first)
        XCTAssertTrue(first.enqueueTagReread(everything))
        try await waitUntilHeld(first, setup, after: 60)
        first.pauseUserTagReread(sourceID: Self.sourceID)
        try await waitUntil("the source is free") { !first.batchRereadingSourceIDs.contains(Self.sourceID) }
        XCTAssertEqual(titles(setup).filter { $0.hasPrefix("New") }.count, 60, "what was read is kept")
        await first.tagRereadJournal.waitUntilIdle()

        await setup.connector.hold(after: nil)
        let second = try await makeService(setup)
        await second.restoreTagRereads()
        let restored = try XCTUnwrap(batch(second))
        XCTAssertEqual(restored.phase, .paused, "a batch the user paused does not go on by itself")
        XCTAssertEqual(restored.total, 130)
        XCTAssertEqual(restored.processed, 60, "it goes on right behind the songs that were read")
        XCTAssertFalse(second.userTagRereadStoppedByItself(forSource: Self.sourceID))
        second.resumeUserTagReread(sourceID: Self.sourceID)
        let result = try await finish(second, "the rest is read")
        XCTAssertEqual(result.total, 130)
        XCTAssertEqual(result.completed, 130)
        XCTAssertEqual(titles(setup), newTitles(0..<130))
        await second.tagRereadJournal.waitUntilIdle()
        let left = await second.tagRereadJournal.load()
        XCTAssertTrue(left.isEmpty, "nothing is left to go on with")
        first.cancelUserTagReread(sourceID: Self.sourceID)
    }

    func testALargeBatchWaitsForWiFiAndSurvivesTheAppBeingClosed() async throws {
        let setup = try await makeSetup("wifi", count: 120)
        let first = try await makeService(setup)
        first.tagRereadNetworkIsBlocked = { true }
        // 几首的同单首的「重新读取」:点了就读。
        let few = setup.songs.prefix(3).map(\.id)
        XCTAssertTrue(first.enqueueTagReread(TagRereadOrder(sourceID: Self.sourceID, origin: "album:tide", ids: .memory(few))))
        let small = try await finish(first, "a few songs are read right away")
        XCTAssertEqual(small.completed, 3)

        let everything = try await wholeSource(setup, first)
        XCTAssertTrue(first.enqueueTagReread(everything))
        try await waitUntil("it waits for Wi-Fi") { first.tagRereadHolds[Self.sourceID] == .waitingForWiFi }
        XCTAssertEqual(batch(first)?.phase, .running)
        XCTAssertEqual(batch(first)?.processed, 0)
        XCTAssertFalse(first.batchRereadingSourceIDs.contains(Self.sourceID), "other readers can use the source meanwhile")
        await first.tagRereadJournal.waitUntilIdle()

        let second = try await makeService(setup)
        await second.restoreTagRereads()
        let result = try await finish(second, "it goes on by itself the next time the app is opened")
        XCTAssertEqual(result.total, 120)
        XCTAssertEqual(result.completed, 120)
        XCTAssertNil(second.tagRereadHolds[Self.sourceID])
        XCTAssertEqual(titles(setup), newTitles(0..<120))
        first.cancelUserTagReread(sourceID: Self.sourceID)
    }

    func testSongsAreNotCountedAsFailedWhileTheSourceIsUnreachable() async throws {
        try await assertWaits(for: SourceError.authenticationFailed, "outage")
    }

    /// 网盘限流也是停下来等,不把后面的歌一首首试成失败。
    func testSongsAreNotCountedAsFailedWhileTheSourceIsRateLimited() async throws {
        try await assertWaits(for: CloudDriveError.rateLimited, "crowded")
    }

    private func assertWaits(for failure: any Error, _ name: String) async throws {
        let setup = try await makeSetup(name, count: 110)
        await setup.connector.fail(with: failure)
        let service = try await makeService(setup)
        let everything = try await wholeSource(setup, service)
        XCTAssertTrue(service.enqueueTagReread(everything))
        try await waitUntil("it stops trying", timeout: .seconds(30)) {
            service.tagRereadHolds[Self.sourceID] == .sourceUnreachable
        }
        XCTAssertEqual(batch(service)?.processed, 0)
        XCTAssertEqual(batch(service)?.total, 110)
        XCTAssertFalse(service.batchRereadingSourceIDs.contains(Self.sourceID))

        await setup.connector.fail(with: nil)
        service.tagRereadFeeds[Self.sourceID]?.retryAt = nil
        let result = try await finish(service, "it goes on once the source answers")
        XCTAssertEqual(result.completed, 110)
        XCTAssertEqual(result.failed, 0)
    }

    /// 读着读着 App 没了:一次接着读,连着两次都没往前走就停下,说明原因,等用户点继续。
    func testABatchThatEndsTheAppTwiceIsLeftPaused() async throws {
        let setup = try await makeSetup("stalled", count: 2)
        let ids = setup.songs.map(\.id)
        for abruptEnds in 0...1 {
            let service = try await makeService(setup)
            service.tagRereadJournal.save(TagRereadRecord(
                id: UUID(), sourceID: Self.sourceID, parts: [.init(id: UUID(), origin: "album:tide", unread: ids)],
                isReading: true, abruptEnds: abruptEnds
            ))
            await service.restoreTagRereads()
            let stops = abruptEnds + 1 == TagRereadPolicy.abruptEndsBeforePausing
            XCTAssertEqual(batch(service)?.phase, stops ? .paused : .running)
            XCTAssertEqual(service.userTagRereadStoppedByItself(forSource: Self.sourceID), stops)
            if stops { service.resumeUserTagReread(sourceID: Self.sourceID) }
            XCTAssertFalse(service.userTagRereadStoppedByItself(forSource: Self.sourceID))
            let result = try await finish(service, "it goes on, by itself or when the user says so")
            XCTAssertEqual(result.completed, 2)
        }
    }

    func testARemovedSourceLeavesNoBatchBehind() async throws {
        let setup = try await makeSetup("removed", count: 120)
        let service = try await makeService(setup)
        let everything = try await wholeSource(setup, service)
        XCTAssertTrue(service.enqueueTagReread(everything))
        service.pauseUserTagReread(sourceID: Self.sourceID)
        await service.discardWorkNow(forSourceIDs: [Self.sourceID], knownSongIDs: [])
        XCTAssertNil(batch(service))
        await service.tagRereadJournal.waitUntilIdle()
        let left = await service.tagRereadJournal.load()
        XCTAssertTrue(left.isEmpty)
    }

    /// 只有一个读取位(放着歌),自动补读还有一长串没读:重读照样往前走,自动补读也没停。
    func testALargeBatchMovesForwardBesideAFullAutomaticQueue() async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: MetadataBackfillService.wifiOnlyDefaultsKey)
        defaults.set(false, forKey: MetadataBackfillService.wifiOnlyDefaultsKey)
        defer { defaults.set(previous, forKey: MetadataBackfillService.wifiOnlyDefaultsKey) }
        let (waiting, cellar) = try makeFiles("cellar", count: 200, sourceID: Self.cellarID) { _, song in
            song.duration = 0
            return nil
        }
        let attic = try await makeSetup("shared", count: 110)
        attic.library.addSongs(waiting, affectedSourceIDs: [Self.cellarID])
        await assertShadowMatches(attic.library, "cellar")
        let sources = [
            MusicSource(id: Self.sourceID, name: "Attic NAS", type: .smb),
            MusicSource(id: Self.cellarID, name: "Cellar NAS", type: .smb),
        ]
        let setup = Setup(
            songs: attic.songs, library: attic.library,
            manager: SourceManager(sourcesProvider: { sources }, connectorFactory: {
                $0.id == Self.cellarID ? cellar : attic.connector
            }),
            connector: attic.connector, state: attic.state
        )
        let service = try await makeService(setup, isPlaying: { true })
        service.automaticWorkIsAllowed = { true }
        service.start()
        let start = ContinuousClock.now
        while await cellar.opened.count < 3, start.duration(to: .now) < .seconds(30) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(service.automaticReadingBudget.workerCount, 1)
        XCTAssertEqual(service.tagRereadBudget(sourceID: Self.sourceID).workerCount, 1)

        let everything = try await wholeSource(setup, service)
        let before = await cellar.opened.count
        XCTAssertGreaterThanOrEqual(before, 3, "automatic reading is under way")
        XCTAssertTrue(service.enqueueTagReread(everything))
        try await waitUntil("the reread moves forward", timeout: .seconds(40)) { (batch(service)?.processed ?? 0) >= 12 }
        let meanwhile = await cellar.opened.count - before
        XCTAssertGreaterThanOrEqual(meanwhile, 8, "new songs do not wait until the reread is done")
        XCTAssertLessThanOrEqual(meanwhile, 16, "and do not take more than their turn")
        service.cancelUserTagReread(sourceID: Self.sourceID)
        service.stop()
        await service.waitUntilIdle()
    }

    /// 读取位全归「恢复文件标签」、文件夹扫描里的重读和点名的几首;只有读大名单时才和自动补读分。
    func testOnlyALongListSharesItsReadingSlots() async throws {
        let setup = try await makeSetup("slots", count: 110)
        let service = try await makeService(setup)
        XCTAssertFalse(service.sharesReadingSlotsWithTagRereads)
        let budget = service.automaticReadingBudget.workerCount
        XCTAssertEqual(service.executionLimits.workerCount, budget)

        await setup.connector.hold(after: 5)
        XCTAssertTrue(service.enqueueTagReread(album(setup.songs.prefix(10))))
        try await waitUntilHeld(service, setup, after: 5)
        XCTAssertFalse(service.sharesReadingSlotsWithTagRereads)
        XCTAssertEqual(service.executionLimits.workerCount, 0)

        await setup.connector.hold(after: 30)
        let everything = try await wholeSource(setup, service)
        XCTAssertTrue(service.enqueueTagReread(everything))
        try await waitUntilHeld(service, setup, after: 30)
        XCTAssertTrue(service.sharesReadingSlotsWithTagRereads)
        XCTAssertEqual(service.executionLimits.workerCount, 1)
        // 别的音乐源上在恢复文件标签。
        _ = service.beginRegisteredTagReread(sourceID: Self.cellarID)
        XCTAssertFalse(service.sharesReadingSlotsWithTagRereads)
        XCTAssertEqual(service.executionLimits.workerCount, 0)
        XCTAssertLessThan(
            service.tagRereadLimits(sourceID: Self.sourceID).workerCount,
            service.tagRereadBudget(sourceID: Self.sourceID).workerCount, "it gets at least one slot"
        )
        service.endRegisteredTagReread(sourceID: Self.cellarID)
        await setup.connector.hold(after: nil)
        let result = try await finish(service, "everything is read")
        XCTAssertEqual(result.completed, 110)
        XCTAssertEqual(service.executionLimits.workerCount, budget)
    }

    /// 刚点的歌正等着从同一个 NAS 出声:几个小时的重读让一让,点名的几首照旧马上读。
    func testALargeBatchLetsPlaybackLoadFirst() async throws {
        let setup = try await makeSetup("playback", count: 110)
        let isLoading = Box(true)
        let service = try await makeService(setup, isLoading: { $0 == Self.sourceID && isLoading.value })
        let everything = try await wholeSource(setup, service)
        XCTAssertTrue(service.enqueueTagReread(everything))
        try await waitUntil("the batch has the source") { service.batchRereadingSourceIDs.contains(Self.sourceID) }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(batch(service)?.processed, 0, "no tag read competes with the song that is starting")
        XCTAssertTrue(service.enqueueTagReread(album(setup.songs.suffix(2))))
        try await waitUntil("the album is read at once") { batch(service)?.completed == 2 }
        XCTAssertEqual(batch(service)?.processed, 2)
        isLoading.value = false
        let result = try await finish(service, "the batch goes on once the song plays")
        XCTAssertEqual(result.completed, 110)
    }

    /// 百度网盘这类每首要先换下载地址的:一段一次换好,不是一首问一次。
    func testDownloadLinksAreResolvedForAWholePartAtOnce() async throws {
        let setup = try await makeSetup("links", count: 110)
        let service = try await makeService(setup)
        let everything = try await wholeSource(setup, service)
        XCTAssertTrue(service.enqueueTagReread(everything))
        _ = try await finish(service, "every song is read")
        let asked = await setup.connector.prefetched
        XCTAssertEqual(asked.map(\.count), [48, 48, 14])
        XCTAssertEqual(Set(asked.joined()), Set(setup.songs.map(\.filePath)))
    }

    /// 本地文件夹和群晖平时以文件夹里的图为准;用户点了重新读取,文件里的内嵌封面换掉那张通用的,和别的文件源一样。
    func testTheEmbeddedPictureReplacesTheFoldersWhenTheUserAsks() async throws {
        let picked = "selected-" + String(repeating: "ab", count: 32) + ".jpg"
        let pictures: [UIColor?] = [.red, .green, .blue, nil]
        let setup = try await makeSetup("covers", count: 4) { index, song in
            song.coverArtFileName = ["/cover.jpg", "/001.jpg", picked, "/cover.jpg"][index]
            return pictures[index].flatMap(Self.jpeg)
        }
        let service = try await makeService(setup, bareOnly: [Self.sourceID])
        let cover = { (index: Int) in setup.library.storedSong(id: setup.songs[index].id)?.coverArtFileName }
        // 不是用户点的那几处(播放时补读、修旧歌词)不动封面。
        guard case .completed = await service.rereadTags(songID: setup.songs[0].id) else { return XCTFail("not read") }
        XCTAssertEqual(cover(0), "/cover.jpg")

        XCTAssertTrue(service.enqueueTagReread(album(setup.songs)))
        let result = try await finish(service, "the album is read")
        XCTAssertEqual(result.completed, 4)
        XCTAssertEqual(StoredArtworkOrigin.resolve(cover(0)), .embedded, "the folder's picture gives way")
        XCTAssertEqual(cover(1), "/001.jpg", "a picture named after the song stays")
        XCTAssertEqual(cover(2), picked, "so does one the user picked")
        XCTAssertEqual(cover(3), "/cover.jpg", "there is nothing inside this file")
        XCTAssertEqual(titles(setup), newTitles(0..<4))
    }

    /// 读好还没写进曲库的,曲库里看着还是没读过:自动补读不去再读一遍。
    func testSongsWaitingToBeWrittenAreNotPickedForAutomaticReading() async throws {
        let setup = try await makeSetup("unwritten", count: 110) { _, song in
            song.duration = 0
            return nil
        }
        let service = try await makeService(setup)
        let everything = try await wholeSource(setup, service)
        await setup.connector.hold(after: 20)
        XCTAssertTrue(service.enqueueTagReread(everything))
        try await waitUntilHeld(service, setup, after: 20)
        let read = service.unwrittenTagRereadSongIDs
        XCTAssertEqual(read.count, 20)
        let input = service.makeBatchSelectionInput(limit: 200, allowedSourceIDs: nil)
        for song in setup.songs where read.contains(song.id) {
            XCTAssertEqual(setup.library.storedSong(id: song.id)?.duration, 0, "not in the library yet")
            XCTAssertFalse(input.admits(song), "already read: \(song.id)")
        }
        XCTAssertTrue(input.admits(setup.songs[109]))
        await setup.connector.hold(after: nil)
        _ = try await finish(service, "every song is read")
        XCTAssertTrue(service.unwrittenTagRereadSongIDs.isEmpty)
    }

    /// 读好的那一行还没写,用户恢复了文件标签:写进去的不能把他刚撤掉的改动带回来。
    func testRestoringFileTagsWhileARowWaitsDoesNotBringTheEditBack() async throws {
        let setup = try await makeSetup("restored", count: 110) { index, song in
            guard index == 0 else { return nil }
            song.title = "Mine"
            song.userMetadataEditedAt = Date(timeIntervalSince1970: 1_700_000_000)
            return nil
        }
        let service = try await makeService(setup)
        let everything = try await wholeSource(setup, service)
        await setup.connector.hold(after: 20)
        XCTAssertTrue(service.enqueueTagReread(everything))
        try await waitUntilHeld(service, setup, after: 20)
        let edited = setup.songs[0].id
        XCTAssertTrue(service.unwrittenTagRereadSongIDs.contains(edited), "read with the edit, not written yet")

        let restoring = Task { await service.restoreFileTags(songIDs: [edited]) }
        try await waitUntil("the restore asks for the source") { service.tagRereadYieldRequests[Self.sourceID] == 1 }
        await setup.connector.hold(after: nil)
        let restored = await restoring.value
        XCTAssertEqual(restored.completed, 1)
        XCTAssertEqual(setup.library.storedSong(id: edited)?.title, "New 0")
        XCTAssertNil(setup.library.storedSong(id: edited)?.userMetadataEditedAt)
        let result = try await finish(service, "the rest is read")
        XCTAssertEqual(result.completed, 110)
        XCTAssertEqual(titles(setup), newTitles(0..<110))
    }

    /// Mac 退出 App 没有「退到后台」那一步:读好的当场写进曲库,走到哪里也记下。
    func testQuittingWritesWhatWasRead() async throws {
        let setup = try await makeSetup("quit", count: 110)
        let service = try await makeService(setup)
        let everything = try await wholeSource(setup, service)
        await setup.connector.hold(after: 20)
        XCTAssertTrue(service.enqueueTagReread(everything))
        try await waitUntilHeld(service, setup, after: 20)
        XCTAssertEqual(titles(setup).filter { $0.hasPrefix("New") }.count, 0, "rows are written together")
        service.saveTagRereadsBeforeExit()
        XCTAssertEqual(titles(setup).filter { $0.hasPrefix("New") }.count, 20)
        let left = await service.tagRereadJournal.load()
        let saved = try XCTUnwrap(left.first)
        XCTAssertEqual(saved.completed, 20)
        XCTAssertEqual(saved.remaining, 90)
        XCTAssertFalse(saved.isReading)
        service.cancelUserTagReread(sourceID: Self.sourceID)
    }
}

/// 从一个本机目录里读的「NAS」。`hold(after:)`:读过这么多首之后别的先等着;`fail(with:)`:每次读都报这个错。
private actor TagFixtureConnector: MusicSourceConnector {
    let sourceID: String
    private let root: URL
    private var limit: Int?
    private var failure: (any Error)?
    private var admitted: Set<String> = []
    /// 此刻卡在门口等着的有几首。
    private(set) var held = 0
    /// 每次一起换下载地址的那些。
    private(set) var prefetched: [[String]] = []
    /// 真的读到了的。
    private(set) var opened: Set<String> = []

    init(sourceID: String, root: URL) {
        self.sourceID = sourceID
        self.root = root
    }

    func hold(after count: Int?) { limit = count }
    func fail(with error: (any Error)?) { failure = error }

    func prefetchMetadata(paths: [String]) async { prefetched.append(paths) }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }

    func localURL(for path: String) async throws -> URL {
        guard path.hasSuffix(".mp3") else { throw SourceError.fileNotFound(path) }
        held += 1
        defer { held -= 1 }
        while !admitted.contains(path), let limit, admitted.count >= limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        admitted.insert(path)
        if let failure { throw failure }
        opened.insert(path)
        return root.appendingPathComponent(String(path.dropFirst()))
    }

    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}
