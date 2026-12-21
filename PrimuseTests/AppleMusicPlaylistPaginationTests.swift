import CoreGraphics
import Foundation
import ImageIO
import MusicKit
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class AppleMusicLibraryReconciliationTests: XCTestCase {
    private typealias MusicLibrary = Primuse.MusicLibrary
    private typealias Song = PrimuseKit.Song

    private let sourceID = AppleMusicLibraryService.systemSourceID
    private let mirrorID = AppleMusicLibraryService.systemPlaylistID

    private func song(_ id: String, sourceID: String? = nil) -> Song {
        Song(id: id, title: id, duration: 180, fileFormat: .mp3,
             filePath: id, sourceID: sourceID ?? self.sourceID)
    }

    private func withLibrary(
        _ body: (MusicLibrary, AppleMusicLibraryService) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "AppleMusicReconciliation-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory, searchIndexDefaults: defaults)
        await library.whenReady()
        library.updateAppleMusicSourceInstalled(true)
        let appleMusic = AppleMusicService(playbackSettings: PlaybackSettingsStore(), library: library)
        let service = AppleMusicLibraryService(library: library, appleMusic: appleMusic, defaults: defaults)
        try await body(library, service)
        await library.waitForPendingIndex()
        _ = await library.persistNowAndWait(materializePortableSnapshot: false)
    }

    private func commit(
        _ songs: [Song], to library: MusicLibrary, using service: AppleMusicLibraryService,
        completeDeviceLibrary: Bool = true
    ) async {
        let access = AppleMusicLibraryAccess(
            storefrontCountryCode: nil, canPlayCatalogContent: false, canBecomeSubscriber: true
        )
        let prepared = await library.prepareIncomingSongsOffMain(songs)
        service.commitLibrarySongs(
            prepared, librarySongIDs: songs.map(\.id),
            syncMode: access.syncMode(hasCompleteDeviceLibrary: completeDeviceLibrary)
        )
        await library.waitForPendingIndex()
    }

    func testUnsavedCatalogDislikeIsReversibleAndFollowsTheSongIntoTheLibrary() async throws {
        try await withLibrary { library, service in
            let catalogID = "123456789"
            let rowID = AppleMusicLibraryService.primuseSongID(forItemID: catalogID)
            service.setCatalogDisliked(true, itemID: catalogID)
            XCTAssertEqual(service.dislikedCatalogIDs, [catalogID])
            XCTAssertNil(library.song(id: rowID))
            service.setCatalogDisliked(false, itemID: catalogID)
            XCTAssertTrue(service.dislikedCatalogIDs.isEmpty)

            service.setCatalogDisliked(true, itemID: catalogID)
            var imported = song(rowID)
            imported.filePath = catalogID
            await commit([imported], to: library, using: service)
            XCTAssertTrue(service.dislikedCatalogIDs.isEmpty)
            XCTAssertTrue(library.isDisliked(songID: rowID))
        }
    }

    func testSystemDeletionUpdatesSongsCountAndMirrorWithoutSubscription() async throws {
        try await withLibrary { library, service in
            let imported = [song("local-1"), song("local-2"), song("local-3")]
            let unrelated = song("nas-song", sourceID: "nas")
            library.addSongs([unrelated])
            await commit(imported, to: library, using: service)
            await commit([imported[2]], to: library, using: service)

            XCTAssertNil(library.song(id: imported[0].id))
            XCTAssertNil(library.song(id: imported[1].id))
            XCTAssertEqual(library.songCountsBySourceID()[sourceID], 1)
            XCTAssertEqual(library.rawSongIDs(forPlaylist: mirrorID), [imported[2].id])
            XCTAssertNotNil(library.song(id: unrelated.id))

            // A later re-import is allowed: reconciliation must not create a deletion tombstone.
            await commit(imported, to: library, using: service)
            XCTAssertEqual(library.songCountsBySourceID()[sourceID], 3)
        }
    }

    func testDeletingLastSystemSongClearsLibraryMirrorWithoutSubscription() async throws {
        try await withLibrary { library, service in
            await commit([song("last-local")], to: library, using: service)
            await commit([], to: library, using: service)
            XCTAssertEqual(library.songCountsBySourceID()[sourceID] ?? 0, 0)
            XCTAssertTrue(library.rawSongIDs(forPlaylist: mirrorID).isEmpty)
        }
    }

    func testSystemDeletionAlsoClearsLocallyRemovedEntries() async throws {
        try await withLibrary { library, service in
            let imported = [song("removed-1"), song("removed-2"), song("remaining")]
            await commit(imported, to: library, using: service)
            try library.removeSongsFromThisDevice(Array(imported.prefix(2)))
            XCTAssertEqual(library.locallyRemovedCount(forSourceID: sourceID), 2)
            await commit([imported[2]], to: library, using: service)
            XCTAssertEqual(library.locallyRemovedCount(forSourceID: sourceID), 0)
            XCTAssertEqual(library.rawSongIDs(forPlaylist: mirrorID), [imported[2].id])
        }
    }

    func testPartialFallbackStillPreservesExistingSongsAndMirror() async throws {
        try await withLibrary { library, service in
            let existing = [song("cloud-1"), song("local-2")]
            await commit(existing, to: library, using: service)
            await commit([existing[1]], to: library, using: service, completeDeviceLibrary: false)
            await commit([], to: library, using: service, completeDeviceLibrary: false)
            XCTAssertEqual(library.songCountsBySourceID()[sourceID], 2)
            XCTAssertEqual(library.rawSongIDs(forPlaylist: mirrorID), existing.map(\.id))
        }
    }
}

@MainActor
final class AppleMusicImportedMetadataTests: XCTestCase {
    private func song(_ itemID: String = UUID().uuidString) -> PrimuseKit.Song {
        PrimuseKit.Song(
            id: AppleMusicLibraryService.primuseSongID(forItemID: itemID),
            title: "纸船", albumTitle: "虚构的港湾", artistName: "灯塔合奏团",
            fileFormat: .mp3, filePath: itemID, sourceID: AppleMusicLibraryIdentity.sourceID
        )
    }

    private func artwork() throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 12, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 0.9, green: 0.3, blue: 0.4, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 12, height: 12))
        let data = NSMutableData()
        let output = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(output, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        return data as Data
    }

    private func temporaryStore() -> MetadataAssetStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return MetadataAssetStore(storageDirectory: root)
    }

    func testLeavingPlaybackDuringLookupKeepsLyricsOnlyForTheRequestedImport() async {
        let store = temporaryStore()
        let ledger = AutomaticOnlineLyricsLedger()
        let first = song(), next = song()
        let started = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let request = Task {
            defer { started.continuation.finish() }
            return await LyricsLoader.resolveAppleMusicLyrics(
                for: first, allowsAutomaticOnlineLyrics: true, store: store, fetchEmbedded: { [] },
                fetchOnline: {
                    await ledger.appleMusicFallbackLyrics(songID: first.id, store: store) {
                        started.continuation.yield()
                        for await _ in resume.stream { break }
                        return [LyricLine(timestamp: 1, text: "纸帆沿岸转过弯")]
                    }
                }
            )
        }
        for await _ in started.stream { break }
        request.cancel()
        let other = await ledger.appleMusicFallbackLyrics(songID: next.id, store: store) {
            [LyricLine(timestamp: 2, text: "蓝色时针停在港口")]
        }
        resume.continuation.yield()
        resume.continuation.finish()
        let cancelled = await request.value
        XCTAssertTrue(cancelled.isEmpty)
        let replay = await LyricsLoader.resolveAppleMusicLyrics(
            for: first, allowsAutomaticOnlineLyrics: true, store: store,
            fetchEmbedded: { XCTFail("Already cached"); return nil },
            fetchOnline: { XCTFail("Must not repeat the lookup"); return nil }
        )
        let nextCache = await store.cachedLyrics(forSongID: next.id)
        XCTAssertEqual(replay.map(\.text), ["纸帆沿岸转过弯"])
        XCTAssertEqual(other?.map(\.text), ["蓝色时针停在港口"])
        XCTAssertEqual(nextCache?.map(\.text), other?.map(\.text))
    }

    func testEditOrClearDuringOnlineLookupWinsOverLateLyrics() async {
        let store = temporaryStore()
        let ledger = AutomaticOnlineLyricsLedger()
        for clear in [false, true] {
            let id = song().id
            let result = await ledger.appleMusicFallbackLyrics(songID: id, store: store) {
                if clear {
                    await store.markLyricsCleared(forSongID: id)
                } else {
                    await store.cacheLyrics([LyricLine(timestamp: 2, text: "自绘的灯影")], forSongID: id, origin: .user)
                }
                return [LyricLine(timestamp: 1, text: "渡口驶来星星")]
            }
            let cached = await store.cachedLyrics(forSongID: id)
            let cleared = await store.hasUserClearedLyrics(forSongID: id)
            XCTAssertEqual(cleared, clear)
            XCTAssertEqual(result?.map(\.text), clear ? nil : ["自绘的灯影"])
            XCTAssertEqual(cached?.map(\.text), result?.map(\.text))
        }
    }

    func testEmptyFileReadCannotHideANewerDocumentOrUndoAClear() async {
        let store = temporaryStore()
        for clear in [false, true] {
            let item = song()
            let result = await LyricsLoader.resolveAppleMusicLyrics(
                for: item, allowsAutomaticOnlineLyrics: false, store: store,
                fetchEmbedded: {
                    if clear {
                        await store.markLyricsCleared(forSongID: item.id)
                        return [LyricLine(timestamp: 3, text: "渐远的白云")]
                    }
                    await store.cacheLyrics([LyricLine(timestamp: 1, text: "海岸线外")], forSongID: item.id, origin: .user)
                    return nil
                }, fetchOnline: { XCTFail("Editor must not start a search"); return nil }
            )
            XCTAssertEqual(result.map(\.text), clear ? [] : ["海岸线外"])
        }
    }

    func testShortPictureDescriptionOnlyRecoversCompleteImages() throws {
        let jpeg = try artwork()
        let prefix = Data("Cover (front)\0".utf8)
        XCTAssertEqual(AppleMusicLocalFileReader.embeddedArtwork(jpeg), jpeg)
        XCTAssertEqual(AppleMusicLocalFileReader.embeddedArtwork(prefix + jpeg), jpeg)
        XCTAssertEqual(AppleMusicLocalFileReader.embeddedArtwork((prefix + jpeg).dropFirst(2)), jpeg)
        XCTAssertNil(AppleMusicLocalFileReader.embeddedArtwork(prefix + jpeg.dropLast(2)))
        XCTAssertNil(AppleMusicLocalFileReader.embeddedArtwork(prefix + Data([0xff, 0xd9])))
        XCTAssertNil(AppleMusicLocalFileReader.embeddedArtwork(Data(repeating: 65, count: 64) + jpeg))
    }

    func testScrapedArtworkRequiresTheMatchingLibraryRowAndItsReference() async throws {
        let store = temporaryStore()
        var item = song()
        let data = try artwork()
        let reference = await store.storeAttributedCover(data, songID: nil, origin: .scraped)
        item.coverArtFileName = try XCTUnwrap(reference)
        let found = await AppleMusicLocalFileReader.scrapedArtwork(
            for: item, songID: item.id, amID: item.filePath, store: store)
        let other = await AppleMusicLocalFileReader.scrapedArtwork(
            for: item, songID: item.id, amID: song().filePath, store: store)
        XCTAssertEqual(found, data)
        XCTAssertNil(other)
        await store.cacheCover(data, forSongID: item.id)
        item.coverArtFileName = nil
        let stale = await AppleMusicLocalFileReader.scrapedArtwork(
            for: item, songID: item.id, amID: item.filePath, store: store)
        XCTAssertNil(stale)
    }

    func testMissingCoverOnlyFillsTheSameUneditedImportedFile() {
        let item = song()
        XCTAssertNil(PlaybackArtworkAutoFill.searchTerms(for: item))
        XCTAssertNotNil(PlaybackArtworkAutoFill.searchTerms(for: item, isImportedFile: true))
        XCTAssertTrue(PlaybackArtworkAutoFill.acceptsImportedCover(for: item, playing: item, stored: item))
        XCTAssertFalse(PlaybackArtworkAutoFill.acceptsImportedCover(for: item, playing: song(), stored: item))
        XCTAssertFalse(PlaybackArtworkAutoFill.acceptsImportedCover(for: item, playing: item, stored: nil))
        var updated = item
        updated.albumTitle = nil
        XCTAssertNil(PlaybackArtworkAutoFill.searchTerms(for: updated, isImportedFile: true))
        updated.albumTitle = "另一张专辑"
        XCTAssertFalse(PlaybackArtworkAutoFill.acceptsImportedCover(for: item, playing: item, stored: updated))
        updated = item
        updated.coverArtFileName = ""
        XCTAssertFalse(PlaybackArtworkAutoFill.acceptsImportedCover(for: item, playing: item, stored: updated))
        updated.coverArtFileName = "selected-" + String(repeating: "d", count: 64) + ".jpg"
        XCTAssertFalse(PlaybackArtworkAutoFill.acceptsImportedCover(for: item, playing: item, stored: updated))
        XCTAssertNil(PlaybackArtworkAutoFill.searchTerms(for: updated, isImportedFile: true))
    }

    func testSyncKeepsScrapedCoverOnlyWhileSameImportStillLacksArtwork() {
        var existing = song()
        var incoming = existing
        existing.coverArtFileName = "scraped-" + String(repeating: "b", count: 64) + ".jpg"
        func merged(_ row: PrimuseKit.Song) -> String? {
            SongUserMetadataPolicy.preservingUserEdits(from: existing, in: row).coverArtFileName
        }
        XCTAssertEqual(merged(incoming), existing.coverArtFileName)
        XCTAssertNil(merged(song()))
        incoming.coverArtFileName = "musicKit://artwork/replacement"
        XCTAssertEqual(merged(incoming), incoming.coverArtFileName)
        incoming.coverArtFileName = ""
        XCTAssertEqual(merged(incoming), "")
        incoming.coverArtFileName = nil
        incoming.albumTitle = "新专辑"
        XCTAssertNil(merged(incoming))
        incoming.albumTitle = existing.albumTitle
        existing.fileSize = 4_000
        incoming.fileSize = 8_000
        XCTAssertNil(merged(incoming))
    }
}

final class AppleMusicMediaLibraryGateTests: XCTestCase, @unchecked Sendable {
    private actor AccessProbe {
        var active = 0
        var maximumActive = 0
        var completed = 0

        func enter() {
            active += 1
            maximumActive = max(maximumActive, active)
        }

        func leave() {
            active -= 1
            completed += 1
        }
    }

    private enum ReadFailure: Error { case unavailable }

    private nonisolated static func synchronousRequestSetup(
        entered: XCTestExpectation,
        releasedBy semaphore: DispatchSemaphore
    ) -> (onMainThread: Bool, released: Bool) {
        let onMainThread = Thread.isMainThread
        entered.fulfill()
        // MusicKit can block synchronously before its asynchronous response begins.
        let released = semaphore.wait(timeout: .now() + 2) == .success
        return (onMainThread, released)
    }

    private nonisolated static func isRunningOnMainThread() -> Bool {
        Thread.isMainThread
    }

    @MainActor
    func testSynchronousRequestSetupKeepsMainActorResponsive() async {
        let entered = expectation(description: "Synchronous MusicKit setup started")
        let mainActorResponded = DispatchSemaphore(value: 0)
        let read = Task {
            await AppleMusicMediaLibraryGate.run {
                let setup = Self.synchronousRequestSetup(entered: entered, releasedBy: mainActorResponded)
                await MainActor.run { MainActor.preconditionIsolated() }
                return (setup.onMainThread, setup.released, Self.isRunningOnMainThread())
            }
        }
        await fulfillment(of: [entered], timeout: 3)
        MainActor.preconditionIsolated()
        mainActorResponded.signal()
        let (setupWasOnMainThread, respondedDuringSetup, resumedOnMainThread) = await read.value
        XCTAssertFalse(setupWasOnMainThread)
        XCTAssertTrue(respondedDuringSetup, "UI and sync timeout must run while MusicKit setup is blocked")
        XCTAssertFalse(resumedOnMainThread, "Progress reporting must not move subsequent pages onto the main thread")
    }

    @MainActor
    func testLargeLazyPlaylistAdvancesPastFilteredBatchesWithoutReadingOnMain() async throws {
        struct LazyTracks: RandomAccessCollection, Sendable {
            let startIndex = 7
            let endIndex = 47_276
            subscript(index: Int) -> Int {
                XCTAssertFalse(Thread.isMainThread, "Even subscripting a MusicKit collection may query the media library")
                return index
            }
        }
        let tracks = LazyTracks()
        var cursor: Int?
        var count = 0
        var kept: [Int] = []
        repeat {
            let batch = try await AppleMusicMediaLibraryGate.readBatch(tracks, from: cursor) { item -> Int? in
                XCTAssertFalse(Thread.isMainThread)
                return item.isMultiple(of: 503) ? item : nil
            }
            MainActor.preconditionIsolated()
            XCTAssertLessThanOrEqual(batch.count, AppleMusicMediaLibraryGate.batchSize)
            count += batch.count
            kept.append(contentsOf: batch.values)
            cursor = batch.next
        } while cursor != nil
        XCTAssertEqual(count, 47_269)
        XCTAssertEqual(kept, Array(stride(from: 503, to: tracks.endIndex, by: 503)))
    }

    private func item(_ id: String, catalogID: String) throws -> MusicKit.Song {
        let json = """
        {"id":"\(id)","type":"library-songs","attributes":{
          "name":"Fixture \(id)","artistName":"Artist","albumName":"Album","durationInMillis":180000,
          "playParams":{"id":"\(id)","kind":"song","isLibrary":true,"catalogId":"\(catalogID)"}
        }}
        """
        return try JSONDecoder().decode(MusicKit.Song.self, from: Data(json.utf8))
    }

    @MainActor
    func testLibraryProjectionReportsProgressAndResolvesPlaylistAliasesAcrossBatches() async throws {
        let items = try (0...260).map { try item("i.\($0)", catalogID: String(10_000 + $0)) }
        var progressCount = 0
        let result = try await AppleMusicLibraryService.projectLibrary(
            items, mergingInto: AppleMusicTrackIdentityIndex(), progress: { progressCount += 1 }
        ) { item in
            XCTAssertFalse(Thread.isMainThread)
            return .init(item: item, identity: AppleMusicLibraryService.trackIdentity(item),
                         song: AppleMusicLibraryService.toPrimuseSong(item), localID: nil, restriction: nil)
        }
        XCTAssertGreaterThan(progressCount, 1)
        XCTAssertEqual(result.songs.map(\.filePath), items.map { $0.id.rawValue })
        XCTAssertEqual(result.index.count, items.count)
        let alias = try item("10260", catalogID: "10260")
        let extra = try item("i.extra", catalogID: "90001")
        let page = MusicItemCollection<MusicKit.Track>([.song(alias), .song(items[0]), .song(extra)])
        let ids = Set(result.songs.map(\.id))
        let batch = try await AppleMusicMediaLibraryGate.readBatch(page, from: nil) {
            AppleMusicLibraryService.projectPlaylistTrack(
                $0, canonical: result.cache, identities: result.index, librarySongIDs: ids
            )
        }
        XCTAssertEqual(batch.values.map(\.songID), [
            result.songs[260].id, result.songs[0].id, AppleMusicLibraryService.primuseSongID(forItemID: "i.extra")
        ])
        XCTAssertEqual(batch.values.compactMap { $0.playlistOnlySong?.filePath }, ["i.extra"])
    }

    @MainActor
    func testCancellationAtProgressStopsProjectionBeforeAnotherBatch() async throws {
        let first = try item("i.first", catalogID: "1")
        let forbidden = try item("i.next", catalogID: "2")
        let items = Array(repeating: first, count: AppleMusicMediaLibraryGate.batchSize) + [forbidden]
        let work = Task {
            try await AppleMusicLibraryService.projectLibrary(
                items, mergingInto: AppleMusicTrackIdentityIndex(),
                progress: { withUnsafeCurrentTask { $0?.cancel() } }
            ) { item in
                XCTAssertEqual(item.id.rawValue, "i.first")
                return nil
            }
        }
        do {
            _ = try await work.value
            XCTFail("Cancelled projections must not return partial snapshots")
        } catch is CancellationError {}
        let available = await AppleMusicMediaLibraryGate.run { true }
        XCTAssertTrue(available)
    }

    func testSyncAndArtworkReadsRemainExclusiveWhileRequestsSuspend() async throws {
        let probe = AccessProbe()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<24 {
                group.addTask {
                    if index.isMultiple(of: 2) {
                        try await AppleMusicMediaLibraryGate.runOnMainActor {
                            MainActor.preconditionIsolated()
                            await probe.enter()
                            try await Task.sleep(for: .milliseconds(2))
                            MainActor.preconditionIsolated()
                            await probe.leave()
                        }
                    } else {
                        try await AppleMusicMediaLibraryGate.run {
                            await probe.enter()
                            try await Task.sleep(for: .milliseconds(2))
                            await probe.leave()
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
        let maximum = await probe.maximumActive
        let completed = await probe.completed
        XCTAssertEqual(maximum, 1, "Suspended sync requests must exclude background artwork reads")
        XCTAssertEqual(completed, 24)
    }

    func testFailedSyncReleasesAccessForArtwork() async {
        do {
            try await AppleMusicMediaLibraryGate.run {
                await Task.yield()
                throw ReadFailure.unavailable
            }
            XCTFail("Expected the query error")
        } catch is ReadFailure { } catch { XCTFail("Unexpected error: \(error)") }
        let result = await AppleMusicMediaLibraryGate.run { 42 }
        XCTAssertEqual(result, 42)
    }

    func testCancelledSyncReleasesAccessForArtwork() async {
        let entered = expectation(description: "Sync request entered the media library")
        let sync = Task {
            try await AppleMusicMediaLibraryGate.run {
                entered.fulfill()
                try await Task.sleep(for: .seconds(30))
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        sync.cancel()
        do {
            try await sync.value
            XCTFail("Expected cancellation")
        } catch is CancellationError { } catch { XCTFail("Unexpected error: \(error)") }
        let result = await AppleMusicMediaLibraryGate.run { 42 }
        XCTAssertEqual(result, 42)
    }

    func testCancellationDuringSynchronousSetupDiscardsLateResponseAndReleasesAccess() async {
        let entered = expectation(description: "Synchronous request started")
        let finishSetup = DispatchSemaphore(value: 0)
        let sync = Task {
            try await AppleMusicMediaLibraryGate.run {
                _ = Self.synchronousRequestSetup(entered: entered, releasedBy: finishSetup)
                try Task.checkCancellation()
                return ["late-library-row"]
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        sync.cancel()
        finishSetup.signal()
        do {
            _ = try await sync.value
            XCTFail("A timed-out sync must not publish the late response")
        } catch is CancellationError { } catch { XCTFail("Unexpected error: \(error)") }
        let result = await AppleMusicMediaLibraryGate.run { 42 }
        XCTAssertEqual(result, 42)
    }
}

final class AppleMusicLibrarySyncHistoryTests: XCTestCase {
    private func defaults() throws -> UserDefaults {
        let suite = "AppleMusicLibrarySyncHistoryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testInterruptedRefreshSurvivesRelaunchWithoutHidingNewChangesOrAdvancingSyncHistory() throws {
        let defaults = try defaults()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let revision = now.addingTimeInterval(-60)
        AppleMusicLibrarySyncAttempt(modifiedAt: revision, startedAt: now).save(to: defaults)
        let restored = try XCTUnwrap(AppleMusicLibrarySyncAttempt.load(from: defaults))
        XCTAssertTrue(restored.defersRefresh(modifiedAt: revision, now: now.addingTimeInterval(20)))
        XCTAssertFalse(restored.defersRefresh(modifiedAt: revision.addingTimeInterval(1), now: now))
        XCTAssertFalse(restored.defersRefresh(modifiedAt: revision, now: now.addingTimeInterval(-1)))
        XCTAssertFalse(restored.defersRefresh(
            modifiedAt: revision, now: now.addingTimeInterval(AppleMusicLibrarySyncAttempt.retryInterval)
        ))
        XCTAssertNil(AppleMusicLibrarySyncHistory.load(from: defaults).completedAt)
        AppleMusicLibrarySyncAttempt.clear(in: defaults)
        XCTAssertNil(AppleMusicLibrarySyncAttempt.load(from: defaults))
    }

    func testFirstSyncHasNoPreviousTimeAndSurvivesReload() throws {
        let defaults = try defaults()
        var history = AppleMusicLibrarySyncHistory.load(from: defaults)
        XCTAssertNil(history.completedAt)
        XCTAssertNil(history.previousCompletedAt)
        let first = Date(timeIntervalSince1970: 1_793_927_280)
        history.recordCompletion(songCount: 426, at: first, defaults: defaults)
        let restored = AppleMusicLibrarySyncHistory.load(from: defaults)
        XCTAssertEqual(restored.completedAt, first)
        XCTAssertEqual(restored.songCount, 426)
        XCTAssertNil(restored.previousCompletedAt)
    }

    func testResyncKeepsTheImmediatelyPreviousCompletionAcrossRestarts() throws {
        let defaults = try defaults()
        let first = Date(timeIntervalSince1970: 1_793_927_280)
        let second = first.addingTimeInterval(86_400)
        let third = second.addingTimeInterval(86_400)
        var history = AppleMusicLibrarySyncHistory.load(from: defaults)
        history.recordCompletion(songCount: 426, at: first, defaults: defaults)
        history = AppleMusicLibrarySyncHistory.load(from: defaults)
        history.recordCompletion(songCount: 427, at: second, defaults: defaults)
        XCTAssertEqual(history.previousCompletedAt, first)
        XCTAssertEqual(AppleMusicLibrarySyncHistory.load(from: defaults), history)
        history = AppleMusicLibrarySyncHistory.load(from: defaults)
        history.recordCompletion(songCount: 0, at: third, defaults: defaults)
        XCTAssertEqual(history.completedAt, third)
        XCTAssertEqual(history.previousCompletedAt, second)
        XCTAssertEqual(history.songCount, 0)
        XCTAssertEqual(AppleMusicLibrarySyncHistory.load(from: defaults), history)
    }

    func testRemovingTheSourceClearsItsPersistedHistory() throws {
        let defaults = try defaults()
        var history = AppleMusicLibrarySyncHistory()
        history.recordCompletion(songCount: 426, at: Date(), defaults: defaults)
        history.clear(defaults: defaults)
        XCTAssertEqual(history, AppleMusicLibrarySyncHistory())
        XCTAssertEqual(AppleMusicLibrarySyncHistory.load(from: defaults), history)
        history.recordCompletion(songCount: 12, at: Date(), defaults: defaults)
        XCTAssertNil(history.previousCompletedAt)
    }
}

final class AppleMusicPlaylistPaginationTests: XCTestCase, @unchecked Sendable {
    private let link = "https://music.apple.com/us/playlist/fixture/pl.fixture"
    func testInitialAndLaterSDKCancellationStayCancellation() async {
        for later in [false, true] {
            for cancellation in [CancellationError() as any Error, URLError(.cancelled)] {
                let fetcher = ExternalPlaylistFetcher(appleMusicPage: { _ in
                    if !later { throw cancellation }
                    return .init(name: "Fixture", tracks: [Self.track(1)], next: { throw cancellation })
                })
                do { _ = try await fetcher.fetch(sharedText: link); XCTFail("Cancelled imports must not produce a playlist") }
                catch is CancellationError { }
                catch { XCTFail("Lost SDK cancellation: \(error)") }
            }
        }
    }
    func testLaterPageFailureKeepsReadPagesAsIncomplete() async throws {
        for failure in [URLError(.notConnectedToInternet) as any Error, ExternalPlaylistFetcher.FetchError.appleMusicNotAuthorized] {
            let fetcher = ExternalPlaylistFetcher(appleMusicPage: { _ in
                .init(name: "Fixture", tracks: [Self.track(1)], next: {
                    .init(name: "Fixture", tracks: [Self.track(2)], next: { throw failure })
                })
            })
            let result = try await fetcher.fetch(sharedText: link)
            XCTAssertEqual(result.tracks.map(\.externalID), ["1", "2"])
            XCTAssertEqual(result.partialReason, .incomplete, "A missing page must never read as a complete playlist")
        }
    }
    func testAdvertisedContinuationWithoutAPageIsNotComplete() async throws {
        let fetcher = ExternalPlaylistFetcher(appleMusicPage: { _ in
            .init(name: "Fixture", tracks: [Self.track(1)], next: { nil })
        })
        let result = try await fetcher.fetch(sharedText: link)
        XCTAssertEqual(result.tracks.map(\.externalID), ["1"])
        XCTAssertEqual(result.partialReason, .incomplete)
    }
    func testSuccessfulPagesKeepOrderAndStopAtEnd() async throws {
        let fetcher = ExternalPlaylistFetcher(appleMusicPage: { id in
            XCTAssertEqual(id, "pl.fixture")
            return .init(name: "Fixture", tracks: [Self.track(1)], next: {
                .init(name: "Fixture", tracks: [Self.track(2), Self.track(3)])
            })
        })
        let result = try await fetcher.fetch(sharedText: link)
        XCTAssertEqual(result.name, "Fixture")
        XCTAssertEqual(result.tracks.map(\.externalID), ["1", "2", "3"])
        XCTAssertFalse(result.isPartial)
    }
    func testTrackCapDoesNotFetchAnUnneededPage() async throws {
        for extra in [0, 1] {
            let fetcher = ExternalPlaylistFetcher(appleMusicPage: { _ in
                .init(name: "Fixture", tracks: (0..<(ExternalPlaylistFetcher.maximumTracks + extra)).map(Self.track), next: {
                    XCTFail("Cap already reached; must not request another SDK page")
                    return nil
                })
            })
            let result = try await fetcher.fetch(sharedText: link)
            XCTAssertEqual(result.tracks.count, ExternalPlaylistFetcher.maximumTracks)
            XCTAssertEqual(result.tracks.last?.externalID, "9999")
        }
    }
    func testActualTaskCancellationDuringContinuationDoesNotReturnPartialResult() async throws {
        let started = expectation(description: "SDK continuation started")
        let fetcher = ExternalPlaylistFetcher(appleMusicPage: { _ in
            .init(name: "Fixture", tracks: [Self.track(1)], next: {
                started.fulfill()
                try await Task.sleep(for: .seconds(60))
                return .init(name: "Fixture", tracks: [Self.track(2)])
            })
        })
        let link = link
        let task = Task { try await fetcher.fetch(sharedText: link) }
        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled import returned a playlist") }
        catch is CancellationError { }
    }
    func testSDKAuthorizationAndMissingPlaylistErrorsStaySpecific() async {
        for error in [ExternalPlaylistFetcher.FetchError.appleMusicNotAuthorized, .notFoundOrPrivate] {
            let fetcher = ExternalPlaylistFetcher(appleMusicPage: { _ in throw error })
            do { _ = try await fetcher.fetch(sharedText: link); XCTFail("Expected SDK precondition failure") }
            catch let actual as ExternalPlaylistFetcher.FetchError {
                switch (error, actual) {
                case (.appleMusicNotAuthorized, .appleMusicNotAuthorized), (.notFoundOrPrivate, .notFoundOrPrivate): break
                default: XCTFail("Lost specific SDK error")
                }
            } catch { XCTFail("Unexpected error: \(error)") }
        }
    }
    private static func track(_ index: Int) -> ExternalPlaylistTrack {
        .init(title: "Track \(index)", artists: ["Fixture"], externalID: String(index))
    }
}
