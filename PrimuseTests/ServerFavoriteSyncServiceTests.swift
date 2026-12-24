import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

extension MusicLibrary {
    /// 收藏写回会触发后台目录读写，先让这些任务结束，再由测试删除临时库。
    @MainActor
    func finishFavoriteTest() async {
        await waitForPendingIndex()
        _ = await persistNowAndWait(materializePortableSnapshot: false)
        await waitForCatalogMirror()
        guard let mirror = catalogHost?.mirror else { return }
        await mirror.stop()
        await mirror.waitForLocalizedIndexVerificationForTesting()
        mirror.caughtUpCatalog?.close()
    }
}

@MainActor
final class ServerFavoriteSyncServiceTests: XCTestCase {
    func testRefreshRechecksFenceAfterPreparingCatalog() async {
        let source = makeSource(type: .navidrome)
        let song = makeSong(sourceID: source.id, path: "/songs/song-1.flac")
        let manager = FavoriteManagerFake()
        manager.serverItemIDs = ["song-1"]
        let library = FavoriteLibraryFake(songs: [song])
        let service = makeService(source: source, manager: manager, library: library)
        var checks = 0
        await service.refresh(source: source, applyFence: {
            checks += 1
            return checks == 1
        })
        XCTAssertEqual(checks, 2)
        XCTAssertFalse(library.isLiked(songID: song.id))
        XCTAssertTrue(manager.setCalls.isEmpty)
    }

    func testNavidromeRefreshAdmitsEightFavoritesMissingFromTheLocalCatalog() async {
        let source = makeSource(type: .navidrome)
        let existing = makeSong(sourceID: source.id, path: "/songs/existing.flac")
        let missing = (1...8).map { makeSong(sourceID: source.id, path: "/songs/new-\($0).flac") }
        let manager = FavoriteManagerFake()
        manager.serverItemIDs = Set(["existing"] + (1...8).map { "new-\($0)" })
        manager.playableSongs = Dictionary(uniqueKeysWithValues: zip((1...8).map { "new-\($0)" }, missing))
        let library = FavoriteLibraryFake(songs: [existing])
        let service = makeService(source: source, manager: manager, library: library)

        await service.refresh(source: source)

        XCTAssertEqual(library.songs.count, 9)
        XCTAssertTrue(library.songs.allSatisfy { library.isLiked(songID: $0.id) })
        XCTAssertTrue(manager.setCalls.isEmpty, "Reading another client's favorites must not write back to the server")
    }

    func testFnMusicFavoritesUseTrackGUIDsForRefreshAndWriteback() async {
        let source = makeSource(type: .fnMusic)
        let song = makeSong(sourceID: source.id, path: "/fnmusic/tracks/song-1.flac")
        let manager = FavoriteManagerFake()
        manager.serverItemIDs = ["song-1"]
        let library = FavoriteLibraryFake(songs: [song])
        let service = makeService(source: source, manager: manager, library: library)
        await service.refresh(source: source)
        XCTAssertTrue(library.isLiked(songID: song.id))
        library.setLocalLiked(song.id, false)
        service.localLikedStateDidChange(song: song, previous: true, desired: false)
        await service.waitForPendingMutations(sourceID: source.id)
        XCTAssertEqual(manager.setCalls.map(\.itemID), ["song-1"])
        XCTAssertFalse(library.isLiked(songID: song.id))
        XCTAssertTrue(library.errorMessages.isEmpty)
    }

    func testNavidromeStarAndUnstarRoundTripThroughAuthoritativeSnapshots() async {
        let source = makeSource(type: .navidrome)
        let song = makeSong(sourceID: source.id, path: "/songs/song-1.flac")
        let manager = FavoriteManagerFake()
        let library = FavoriteLibraryFake(songs: [song])
        let service = makeService(source: source, manager: manager, library: library)

        library.setLocalLiked(song.id, true)
        service.localLikedStateDidChange(song: song, previous: false, desired: true)
        await service.waitForPendingMutations(sourceID: source.id)

        XCTAssertEqual(manager.setCalls.map(\.itemID), ["song-1"])
        XCTAssertEqual(manager.setCalls.map(\.desired), [true])
        XCTAssertTrue(library.isLiked(songID: song.id))
        XCTAssertTrue(library.errorMessages.isEmpty)

        library.setLocalLiked(song.id, false)
        service.localLikedStateDidChange(song: song, previous: true, desired: false)
        await service.waitForPendingMutations(sourceID: source.id)

        XCTAssertEqual(manager.setCalls.map(\.desired), [true, false])
        XCTAssertFalse(library.isLiked(songID: song.id))
        XCTAssertTrue(library.errorMessages.isEmpty)
    }

    func testRefreshReconcilesOnlySongsOwnedByTheNavidromeSource() async {
        let source = makeSource(type: .navidrome)
        let first = makeSong(sourceID: source.id, path: "/songs/song-1.flac")
        let second = makeSong(sourceID: source.id, path: "/songs/song-2.flac")
        let local = makeSong(sourceID: "local-source", path: "/local/song-3.flac")
        let manager = FavoriteManagerFake()
        manager.serverItemIDs = ["song-2"]
        let library = FavoriteLibraryFake(songs: [first, second, local])
        library.setLocalLiked(first.id, true)
        library.setLocalLiked(local.id, true)
        let service = makeService(source: source, manager: manager, library: library)

        await service.refresh(source: source)

        XCTAssertFalse(library.isLiked(songID: first.id))
        XCTAssertTrue(library.isLiked(songID: second.id))
        XCTAssertTrue(library.isLiked(songID: local.id))
    }

    /// 曲库没装好时(歌曲表与「我喜欢」都还是空的)服务器收藏的对账不落地:那时对出来的「这个源一首都没喜欢」
    /// 不是真的,照着落地就是把这个源的喜欢清掉。装好之后的下一轮照常对。
    func testRefreshLeavesLikesAloneWhileTheLibraryIsNotLoaded() async {
        let source = makeSource(type: .navidrome)
        let first = makeSong(sourceID: source.id, path: "/songs/song-1.flac")
        let second = makeSong(sourceID: source.id, path: "/songs/song-2.flac")
        let manager = FavoriteManagerFake()
        manager.serverItemIDs = ["song-2"]
        let library = FavoriteLibraryFake(songs: [first, second])
        library.setLocalLiked(first.id, true)
        let service = makeService(source: source, manager: manager, library: library)

        library.isLibraryLoaded = false
        await service.refresh(source: source)
        XCTAssertTrue(library.isLiked(songID: first.id), "nothing may be un-liked from a library that is not loaded")
        XCTAssertFalse(library.isLiked(songID: second.id))
        XCTAssertEqual(library.songs.count, 2)

        library.isLibraryLoaded = true
        await service.refresh(source: source)
        XCTAssertFalse(library.isLiked(songID: first.id))
        XCTAssertTrue(library.isLiked(songID: second.id))
    }

    func testIncompleteServerListAddsLikesButNeverRemovesThem() async {
        let source = makeSource(type: .navidrome)
        let kept = makeSong(sourceID: source.id, path: "/songs/song-1.flac")
        let added = makeSong(sourceID: source.id, path: "/songs/song-2.flac")
        let manager = FavoriteManagerFake()
        manager.serverItemIDs = ["song-2"]
        manager.isComplete = false
        let library = FavoriteLibraryFake(songs: [kept, added])
        library.setLocalLiked(kept.id, true)
        let service = makeService(source: source, manager: manager, library: library)

        await service.refresh(source: source)

        XCTAssertTrue(library.isLiked(songID: kept.id))
        XCTAssertTrue(library.isLiked(songID: added.id))
    }

    /// 读不出「这个源现在喜欢了哪些」(目录读不了)不是「一首都没喜欢」:不落地,不把已喜欢的撤掉。
    func testRefreshDoesNothingWhileTheSourcesLikedSongsCannotBeRead() async {
        let source = makeSource(type: .navidrome)
        let kept = makeSong(sourceID: source.id, path: "/songs/song-1.flac")
        let added = makeSong(sourceID: source.id, path: "/songs/song-2.flac")
        let manager = FavoriteManagerFake()
        manager.serverItemIDs = ["song-2"]
        manager.isComplete = false
        let library = FavoriteLibraryFake(songs: [kept, added])
        library.setLocalLiked(kept.id, true)
        let service = makeService(source: source, manager: manager, library: library)

        library.likedStateUnreadable = true
        await service.refresh(source: source)
        XCTAssertTrue(library.isLiked(songID: kept.id), "an unreadable like state must not un-like anything")
        XCTAssertFalse(library.isLiked(songID: added.id), "nothing is applied while the like state is unknown")

        library.likedStateUnreadable = false
        await service.refresh(source: source)
        XCTAssertTrue(library.isLiked(songID: kept.id))
        XCTAssertTrue(library.isLiked(songID: added.id))
    }

    func testStaleRefreshCannotOverwriteMutationCompletedWhileFetchIsInFlight() async {
        let source = makeSource(type: .navidrome)
        let song = makeSong(sourceID: source.id, path: "/songs/song-1.flac")
        let manager = BlockingRefreshFavoriteManager()
        let library = FavoriteLibraryFake(songs: [song])
        let service = makeService(source: source, manager: manager, library: library)

        let refreshTask = Task { @MainActor in
            await service.refresh(source: source)
        }
        await manager.waitForRefresh()

        library.setLocalLiked(song.id, true)
        service.localLikedStateDidChange(song: song, previous: false, desired: true)
        await service.waitForPendingMutations(sourceID: source.id)
        XCTAssertTrue(library.isLiked(songID: song.id))

        manager.releaseRefresh()
        await refreshTask.value

        XCTAssertTrue(library.isLiked(songID: song.id))
    }

    func testStaleRefreshCannotRemoveNewlyConfirmedOnlineFavorite() async throws {
        let source = makeSource(type: .subsonic, username: "reader")
        let song = makeSong(sourceID: source.id, path: "/songs/remote.flac")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(source.id)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: source.id))
        defer {
            CollectionOnlySongStore.shared.replace([], forSourceID: source.id)
            defaults.removePersistentDomain(forName: source.id)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = SourcesStore(storageDirectoryURL: directory)
        store.add(source)
        let library = MusicLibrary(storageDirectory: directory, searchIndexDefaults: defaults)
        library.searchSources = store
        await library.whenReady()
        library.searchFavorites.register([song], sources: store)
        let target = try XCTUnwrap(library.searchFavorites.target(for: song, library: library))
        let manager = BlockingRefreshFavoriteManager()
        let service = ServerFavoriteSyncService(
            sourceManager: manager, sourcesStore: store, library: library, player: FavoritePublisherFake()
        )
        let refresh = Task { await service.refresh(source: source) }
        await manager.waitForRefresh()
        do {
            try await library.searchFavorites.setLiked(true, target: target, song: song, library: library) { _, _, _ in song }
        } catch {
            XCTFail("Failed to confirm online favorite: \(error)")
        }
        manager.releaseRefresh()
        await refresh.value
        await library.waitForPendingIndex()
        XCTAssertTrue(library.isLiked(songID: song.id))
        await library.finishFavoriteTest()
    }

    /// 搜索时服务器说已经喜欢的歌同步进「我喜欢」以后，在那边取消，搜索结果菜单里也要跟着是没喜欢。
    func testUnlikingInTheLibraryClearsTheLikeOfTheSearchResult() async throws {
        let source = makeSource(type: .navidrome, username: "reader")
        let song = makeSong(sourceID: source.id, path: "/songs/remote.flac")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(source.id)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: source.id))
        defer {
            CollectionOnlySongStore.shared.replace([], forSourceID: source.id)
            defaults.removePersistentDomain(forName: source.id)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = SourcesStore(storageDirectoryURL: directory)
        store.add(source)
        let library = MusicLibrary(storageDirectory: directory, searchIndexDefaults: defaults)
        library.searchSources = store
        await library.whenReady()
        let manager = FavoriteManagerFake()
        manager.serverItemIDs = ["remote"]
        manager.playableSongs = ["remote": song]
        let service = ServerFavoriteSyncService(
            sourceManager: manager, sourcesStore: store, library: library, player: FavoritePublisherFake()
        )
        library.likedStateMutationHandler = { [weak service] in
            service?.localLikedStateDidChange(song: $0, previous: $1, desired: $2)
        }
        library.searchFavorites.register([song], sources: store, likedOnServer: [song.id])
        XCTAssertEqual(ServerSongLike.state(of: song, library: library), true)

        await service.refresh(source: source)
        XCTAssertTrue(library.isLiked(songID: song.id))
        XCTAssertEqual(ServerSongLike.state(of: song, library: library), true)

        library.setLiked(songID: song.id, isLiked: false, propagatesServerMutation: true)
        await service.waitForPendingMutations(sourceID: source.id)
        await service.refresh(source: source)
        await library.waitForPendingIndex()
        XCTAssertEqual(manager.setCalls.map(\.desired), [false])
        XCTAssertNil(library.song(id: song.id), "The row was only there because it was liked")
        XCTAssertEqual(ServerSongLike.state(of: song, library: library), false)
        await library.finishFavoriteTest()
    }

    func testAccountSwitchPreservesQueuedNewScopeStateAndBookkeeping() async {
        let accountA = makeSource(type: .navidrome, username: "account-a")
        var accountB = accountA
        accountB.username = "account-b"
        let song = makeSong(sourceID: accountA.id, path: "/songs/song-1.flac")
        let manager = ControlledFavoriteManager()
        let library = FavoriteLibraryFake(songs: [song])
        let sources = FavoriteSourcesFake(sources: [accountA])
        let service = makeService(
            source: accountA,
            manager: manager,
            library: library,
            sourcesStore: sources
        )

        library.setLocalLiked(song.id, true)
        service.localLikedStateDidChange(song: song, previous: false, desired: true)
        await manager.waitForWrite(1)

        sources.replace(accountB)
        library.setLocalLiked(song.id, false)
        library.setLocalLiked(song.id, true)
        service.localLikedStateDidChange(song: song, previous: false, desired: true)

        manager.releaseWrite(1)
        await manager.waitForWrite(2)

        XCTAssertTrue(library.isLiked(songID: song.id))
        XCTAssertEqual(manager.setCalls.map(\.sourceUsername), ["account-a", "account-b"])

        manager.releaseWrite(2)
        await service.waitForPendingMutations(sourceID: accountA.id)

        XCTAssertTrue(library.isLiked(songID: song.id))
        XCTAssertTrue(library.errorMessages.isEmpty)
    }

    func testOldScopeResponseDoesNotRollbackNewAccountState() async {
        let accountA = makeSource(type: .navidrome, username: "account-a")
        var accountB = accountA
        accountB.username = "account-b"
        let song = makeSong(sourceID: accountA.id, path: "/songs/song-1.flac")
        let manager = ControlledFavoriteManager()
        let library = FavoriteLibraryFake(songs: [song])
        let sources = FavoriteSourcesFake(sources: [accountA])
        let service = makeService(
            source: accountA,
            manager: manager,
            library: library,
            sourcesStore: sources
        )

        library.setLocalLiked(song.id, true)
        service.localLikedStateDidChange(song: song, previous: false, desired: true)
        await manager.waitForWrite(1)

        sources.replace(accountB)
        library.setLocalLiked(song.id, true)
        manager.releaseWrite(1)
        await service.waitForPendingMutations(sourceID: accountA.id)

        XCTAssertTrue(library.isLiked(songID: song.id))
        XCTAssertEqual(manager.setCalls.map(\.sourceUsername), ["account-a"])
        XCTAssertTrue(library.errorMessages.isEmpty)
    }

    func testCancelledOldScopeMutationDoesNotRollbackNewAccountState() async {
        let accountA = makeSource(type: .navidrome, username: "account-a")
        var accountB = accountA
        accountB.username = "account-b"
        let song = makeSong(sourceID: accountA.id, path: "/songs/song-1.flac")
        let manager = ControlledFavoriteManager()
        manager.cancelledWriteOrdinals = [1]
        let library = FavoriteLibraryFake(songs: [song])
        let sources = FavoriteSourcesFake(sources: [accountA])
        let service = makeService(
            source: accountA,
            manager: manager,
            library: library,
            sourcesStore: sources
        )

        library.setLocalLiked(song.id, true)
        service.localLikedStateDidChange(song: song, previous: false, desired: true)
        await manager.waitForWrite(1)

        sources.replace(accountB)
        library.setLocalLiked(song.id, true)
        manager.releaseWrite(1)
        await service.waitForPendingMutations(sourceID: accountA.id)

        XCTAssertTrue(library.isLiked(songID: song.id))
        XCTAssertTrue(library.errorMessages.isEmpty)
    }

    func testRecoveryReadsCapturedAccountAndDoesNotApplyAfterAccountSwitch() async {
        let accountA = makeSource(type: .navidrome, username: "account-a")
        var accountB = accountA
        accountB.username = "account-b"
        let song = makeSong(sourceID: accountA.id, path: "/songs/song-1.flac")
        let manager = ControlledFavoriteManager()
        manager.failedWriteOrdinals = [1]
        manager.blocksFetches = true
        let library = FavoriteLibraryFake(songs: [song])
        let sources = FavoriteSourcesFake(sources: [accountA])
        let service = makeService(
            source: accountA,
            manager: manager,
            library: library,
            sourcesStore: sources
        )

        library.setLocalLiked(song.id, true)
        service.localLikedStateDidChange(song: song, previous: false, desired: true)
        await manager.waitForWrite(1)
        manager.releaseWrite(1)
        await manager.waitForFetch(1)

        XCTAssertEqual(manager.fetchForSources.map(\.username), ["account-a"])
        XCTAssertEqual(manager.fetchBySourceIDCount, 0)

        sources.replace(accountB)
        library.setLocalLiked(song.id, true)
        manager.releaseFetch(1)
        await service.waitForPendingMutations(sourceID: accountA.id)

        XCTAssertTrue(library.isLiked(songID: song.id))
        XCTAssertTrue(library.errorMessages.isEmpty)
    }

    func testRefreshIsSkippedWhileMutationIsInFlight() async {
        let source = makeSource(type: .navidrome, username: "account-a")
        let song = makeSong(sourceID: source.id, path: "/songs/song-1.flac")
        let manager = ControlledFavoriteManager()
        let library = FavoriteLibraryFake(songs: [song])
        let sources = FavoriteSourcesFake(sources: [source])
        let service = makeService(
            source: source,
            manager: manager,
            library: library,
            sourcesStore: sources
        )

        library.setLocalLiked(song.id, true)
        service.localLikedStateDidChange(song: song, previous: false, desired: true)
        await manager.waitForWrite(1)

        await service.refresh(source: source)

        XCTAssertTrue(manager.fetchForSources.isEmpty)
        XCTAssertEqual(manager.fetchBySourceIDCount, 0)

        manager.releaseWrite(1)
        await service.waitForPendingMutations(sourceID: source.id)
    }

    func testSupportedSourceMatrixUsesEachProvidersTrackIdentity() async {
        for sourceType in MusicSourceType.allCases {
            let source = makeSource(type: sourceType)
            let path: String
            switch sourceType {
            case .emby, .jellyfin, .plex: path = "/items/item-1.mp3"
            case .fnMusic: path = "/fnmusic/tracks/item-1.mp3"
            case .songloft: path = "/songloft/songs/1.mp3"
            default: path = "/songs/item-1.mp3"
            }
            let song = makeSong(sourceID: source.id, path: path)
            let manager = FavoriteManagerFake()
            let library = FavoriteLibraryFake(songs: [song])
            let service = makeService(source: source, manager: manager, library: library)

            library.setLocalLiked(song.id, true)
            service.localLikedStateDidChange(song: song, previous: false, desired: true)
            await service.waitForPendingMutations(sourceID: source.id)

            let shouldWrite = [MusicSourceType.emby, .jellyfin, .plex, .subsonic, .navidrome, .zspace, .fnMusic, .songloft]
                .contains(sourceType)
            XCTAssertEqual(manager.setCalls.count, shouldWrite ? 1 : 0, "Unexpected call for \(sourceType)")
            XCTAssertTrue(library.isLiked(songID: song.id))
        }
    }

    func testMissingRemoteSongIDAndDeletedSourceRollbackWithoutCallingServer() async {
        let malformedSource = makeSource(type: .navidrome)
        let malformedSong = makeSong(sourceID: malformedSource.id, path: "/albums/not-a-song.mp3")
        let malformedManager = FavoriteManagerFake()
        let malformedLibrary = FavoriteLibraryFake(songs: [malformedSong])
        let malformedService = makeService(
            source: malformedSource,
            manager: malformedManager,
            library: malformedLibrary
        )

        malformedLibrary.setLocalLiked(malformedSong.id, true)
        malformedService.localLikedStateDidChange(song: malformedSong, previous: false, desired: true)

        XCTAssertFalse(malformedLibrary.isLiked(songID: malformedSong.id))
        XCTAssertTrue(malformedManager.setCalls.isEmpty)
        XCTAssertEqual(malformedLibrary.errorMessages.count, 1)

        let deletedSource = makeSource(type: .navidrome, isDeleted: true)
        let deletedSong = makeSong(sourceID: deletedSource.id, path: "/songs/deleted-source.mp3")
        let deletedManager = FavoriteManagerFake()
        let deletedLibrary = FavoriteLibraryFake(songs: [deletedSong])
        let deletedService = makeService(
            source: deletedSource,
            manager: deletedManager,
            library: deletedLibrary
        )

        deletedLibrary.setLocalLiked(deletedSong.id, true)
        deletedService.localLikedStateDidChange(song: deletedSong, previous: false, desired: true)

        XCTAssertFalse(deletedLibrary.isLiked(songID: deletedSong.id))
        XCTAssertTrue(deletedManager.setCalls.isEmpty)
        XCTAssertEqual(deletedLibrary.errorMessages.count, 1)
    }

    func testAmbiguousFailureUsesRecoveryReadAndDoesNotRollbackAcceptedWrite() async {
        let source = makeSource(type: .subsonic)
        let song = makeSong(sourceID: source.id, path: "/songs/song-accepted.mp3")
        let manager = FavoriteManagerFake()
        manager.serverItemIDs = ["song-accepted"]
        manager.setError = URLError(.timedOut)
        let library = FavoriteLibraryFake(songs: [song])
        let service = makeService(source: source, manager: manager, library: library)

        library.setLocalLiked(song.id, true)
        service.localLikedStateDidChange(song: song, previous: false, desired: true)
        await service.waitForPendingMutations(sourceID: source.id)

        XCTAssertTrue(library.isLiked(songID: song.id))
        XCTAssertTrue(library.errorMessages.isEmpty)
        XCTAssertEqual(manager.fetchForSourceCount, 1)
        XCTAssertEqual(manager.fetchBySourceIDCount, 0)
    }

    func testOfflineTimeoutAuthenticationAndRemovedSourceFailuresRollbackClearly() async {
        let failures: [Error] = [
            URLError(.notConnectedToInternet),
            URLError(.timedOut),
            SourceError.authenticationFailed,
            SourceError.fileNotFound("Source not found for favorite update"),
            FavoriteTestError.rejected,
        ]

        for (index, failure) in failures.enumerated() {
            let source = makeSource(id: "source-\(index)", type: .navidrome)
            let song = makeSong(sourceID: source.id, path: "/songs/song-\(index).mp3")
            let manager = FavoriteManagerFake()
            manager.setError = failure
            manager.fetchError = failure
            let library = FavoriteLibraryFake(songs: [song])
            let service = makeService(source: source, manager: manager, library: library)

            library.setLocalLiked(song.id, true)
            service.localLikedStateDidChange(song: song, previous: false, desired: true)
            await service.waitForPendingMutations(sourceID: source.id)

            XCTAssertFalse(library.isLiked(songID: song.id), "Failure \(index) did not roll back")
            XCTAssertEqual(library.errorMessages.count, 1, "Failure \(index) was silent")
        }
    }

    func testRapidToggleRollsBackToInitialConfirmedStateWhenBothWritesFail() async {
        let result = await exerciseRapidToggle(firstWriteSucceeds: false)

        XCTAssertEqual(result.calls, [true, false])
        XCTAssertFalse(result.isLiked)
        XCTAssertEqual(result.errorCount, 1)
    }

    func testRapidToggleRollsBackToFirstConfirmedWriteWhenSecondWriteFails() async {
        let result = await exerciseRapidToggle(firstWriteSucceeds: true)

        XCTAssertEqual(result.calls, [true, false])
        XCTAssertTrue(result.isLiked)
        XCTAssertEqual(result.errorCount, 1)
    }

    private func exerciseRapidToggle(
        firstWriteSucceeds: Bool
    ) async -> (calls: [Bool], isLiked: Bool, errorCount: Int) {
        let source = makeSource(type: .navidrome)
        let song = makeSong(sourceID: source.id, path: "/songs/rapid-song.flac")
        let manager = BlockingFavoriteManager(firstWriteSucceeds: firstWriteSucceeds)
        let library = FavoriteLibraryFake(songs: [song])
        let service = makeService(source: source, manager: manager, library: library)

        library.setLocalLiked(song.id, true)
        service.localLikedStateDidChange(song: song, previous: false, desired: true)
        await manager.waitForFirstWrite()

        library.setLocalLiked(song.id, false)
        service.localLikedStateDidChange(song: song, previous: true, desired: false)
        manager.releaseFirstWrite()
        await service.waitForPendingMutations(sourceID: source.id)

        return (manager.setCalls, library.isLiked(songID: song.id), library.errorMessages.count)
    }

    private func makeService(
        source: MusicSource,
        manager: any ServerFavoriteManaging,
        library: FavoriteLibraryFake,
        sourcesStore: FavoriteSourcesFake? = nil
    ) -> ServerFavoriteSyncService {
        ServerFavoriteSyncService(
            sourceManager: manager,
            sourcesStore: sourcesStore ?? FavoriteSourcesFake(sources: [source]),
            library: library,
            player: FavoritePublisherFake()
        )
    }

    private func makeSource(
        id: String = UUID().uuidString,
        type: MusicSourceType,
        isDeleted: Bool = false,
        username: String? = nil
    ) -> MusicSource {
        MusicSource(
            id: id,
            name: "QA",
            type: type,
            host: "127.0.0.1",
            username: username,
            isDeleted: isDeleted,
            deletedAt: isDeleted ? Date() : nil
        )
    }

    private func makeSong(sourceID: String, path: String) -> Song {
        Song(
            id: "\(sourceID):\(path)",
            title: "QA Song",
            fileFormat: .mp3,
            filePath: path,
            sourceID: sourceID
        )
    }
}

private enum FavoriteTestError: LocalizedError {
    case rejected

    var errorDescription: String? { "Favorite mutation rejected" }
}

@MainActor
private final class FavoriteManagerFake: ServerFavoriteManaging {
    struct SetCall {
        let itemID: String
        let desired: Bool
    }

    var serverItemIDs = Set<String>()
    var isComplete = true
    var playableSongs: [String: Song] = [:]
    var setError: Error?
    var fetchError: Error?
    private(set) var setCalls: [SetCall] = []
    private(set) var fetchForSourceCount = 0
    private(set) var fetchBySourceIDCount = 0

    func fetchServerFavorites(for source: MusicSource) async throws -> ServerFavoriteSnapshot? {
        fetchForSourceCount += 1
        if let fetchError { throw fetchError }
        return ServerFavoriteSnapshot(itemIDs: Array(serverItemIDs), isComplete: isComplete, playableSongs: playableSongs)
    }

    func fetchServerFavorites(sourceID: String) async throws -> ServerFavoriteSnapshot? {
        fetchBySourceIDCount += 1
        if let fetchError { throw fetchError }
        return ServerFavoriteSnapshot(itemIDs: Array(serverItemIDs), isComplete: isComplete, playableSongs: playableSongs)
    }

    func setServerFavorite(
        for song: Song,
        source: MusicSource,
        isFavorite: Bool
    ) async throws -> ServerFavoriteSnapshot? {
        let itemID = ServerPlaylistIdentity.serverItemID(fromFilePath: song.filePath) ?? ""
        setCalls.append(SetCall(itemID: itemID, desired: isFavorite))
        if let setError { throw setError }
        if isFavorite {
            serverItemIDs.insert(itemID)
        } else {
            serverItemIDs.remove(itemID)
        }
        return ServerFavoriteSnapshot(itemIDs: Array(serverItemIDs))
    }
}

@MainActor
private final class BlockingFavoriteManager: ServerFavoriteManaging {
    private let firstWriteSucceeds: Bool
    private var firstWriteStarted = false
    private var firstWriteStartWaiter: CheckedContinuation<Void, Never>?
    private var firstWriteRelease: CheckedContinuation<Void, Never>?
    private var serverItemIDs = Set<String>()
    private(set) var setCalls: [Bool] = []

    init(firstWriteSucceeds: Bool) {
        self.firstWriteSucceeds = firstWriteSucceeds
    }

    func waitForFirstWrite() async {
        if firstWriteStarted { return }
        await withCheckedContinuation { continuation in
            firstWriteStartWaiter = continuation
        }
    }

    func releaseFirstWrite() {
        firstWriteRelease?.resume()
        firstWriteRelease = nil
    }

    func fetchServerFavorites(for source: MusicSource) async throws -> ServerFavoriteSnapshot? {
        throw FavoriteTestError.rejected
    }

    func fetchServerFavorites(sourceID: String) async throws -> ServerFavoriteSnapshot? {
        throw FavoriteTestError.rejected
    }

    func setServerFavorite(
        for song: Song,
        source: MusicSource,
        isFavorite: Bool
    ) async throws -> ServerFavoriteSnapshot? {
        setCalls.append(isFavorite)
        if setCalls.count == 1 {
            firstWriteStarted = true
            firstWriteStartWaiter?.resume()
            firstWriteStartWaiter = nil
            await withCheckedContinuation { continuation in
                firstWriteRelease = continuation
            }
            if firstWriteSucceeds {
                serverItemIDs.insert("rapid-song")
                return ServerFavoriteSnapshot(itemIDs: Array(serverItemIDs))
            }
        }
        throw FavoriteTestError.rejected
    }
}

@MainActor
private final class BlockingRefreshFavoriteManager: ServerFavoriteManaging {
    private var refreshStarted = false
    private var refreshStartWaiter: CheckedContinuation<Void, Never>?
    private var refreshRelease: CheckedContinuation<Void, Never>?
    private var serverItemIDs = Set<String>()

    func waitForRefresh() async {
        if refreshStarted { return }
        await withCheckedContinuation { continuation in
            refreshStartWaiter = continuation
        }
    }

    func releaseRefresh() {
        refreshRelease?.resume()
        refreshRelease = nil
    }

    func fetchServerFavorites(for source: MusicSource) async throws -> ServerFavoriteSnapshot? {
        let staleSnapshot = ServerFavoriteSnapshot(itemIDs: Array(serverItemIDs))
        refreshStarted = true
        refreshStartWaiter?.resume()
        refreshStartWaiter = nil
        await withCheckedContinuation { continuation in
            refreshRelease = continuation
        }
        return staleSnapshot
    }

    func fetchServerFavorites(sourceID: String) async throws -> ServerFavoriteSnapshot? {
        ServerFavoriteSnapshot(itemIDs: Array(serverItemIDs))
    }

    func setServerFavorite(
        for song: Song,
        source: MusicSource,
        isFavorite: Bool
    ) async throws -> ServerFavoriteSnapshot? {
        let itemID = ServerPlaylistIdentity.serverItemID(fromFilePath: song.filePath) ?? ""
        if isFavorite {
            serverItemIDs.insert(itemID)
        } else {
            serverItemIDs.remove(itemID)
        }
        return ServerFavoriteSnapshot(itemIDs: Array(serverItemIDs))
    }
}

@MainActor
private final class ControlledFavoriteManager: ServerFavoriteManaging {
    struct SetCall {
        let itemID: String
        let sourceUsername: String?
        let desired: Bool
    }

    var failedWriteOrdinals = Set<Int>()
    var cancelledWriteOrdinals = Set<Int>()
    var blocksFetches = false
    private(set) var setCalls: [SetCall] = []
    private(set) var fetchForSources: [MusicSource] = []
    private(set) var fetchBySourceIDCount = 0

    private var serverItemIDs = Set<String>()
    private var startedWrites = Set<Int>()
    private var releasedWrites = Set<Int>()
    private var writeStartWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var writeReleaseWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var startedFetches = Set<Int>()
    private var releasedFetches = Set<Int>()
    private var fetchStartWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var fetchReleaseWaiters: [Int: CheckedContinuation<Void, Never>] = [:]

    func waitForWrite(_ ordinal: Int) async {
        guard !startedWrites.contains(ordinal) else { return }
        await withCheckedContinuation { continuation in
            if startedWrites.contains(ordinal) {
                continuation.resume()
            } else {
                writeStartWaiters[ordinal] = continuation
            }
        }
    }

    func releaseWrite(_ ordinal: Int) {
        releasedWrites.insert(ordinal)
        writeReleaseWaiters.removeValue(forKey: ordinal)?.resume()
    }

    func waitForFetch(_ ordinal: Int) async {
        guard !startedFetches.contains(ordinal) else { return }
        await withCheckedContinuation { continuation in
            if startedFetches.contains(ordinal) {
                continuation.resume()
            } else {
                fetchStartWaiters[ordinal] = continuation
            }
        }
    }

    func releaseFetch(_ ordinal: Int) {
        releasedFetches.insert(ordinal)
        fetchReleaseWaiters.removeValue(forKey: ordinal)?.resume()
    }

    func fetchServerFavorites(for source: MusicSource) async throws -> ServerFavoriteSnapshot? {
        fetchForSources.append(source)
        let ordinal = fetchForSources.count
        startedFetches.insert(ordinal)
        fetchStartWaiters.removeValue(forKey: ordinal)?.resume()
        if blocksFetches, !releasedFetches.contains(ordinal) {
            await withCheckedContinuation { continuation in
                fetchReleaseWaiters[ordinal] = continuation
            }
        }
        return ServerFavoriteSnapshot(itemIDs: Array(serverItemIDs))
    }

    func fetchServerFavorites(sourceID: String) async throws -> ServerFavoriteSnapshot? {
        fetchBySourceIDCount += 1
        return ServerFavoriteSnapshot(itemIDs: Array(serverItemIDs))
    }

    func setServerFavorite(
        for song: Song,
        source: MusicSource,
        isFavorite: Bool
    ) async throws -> ServerFavoriteSnapshot? {
        let itemID = ServerPlaylistIdentity.serverItemID(fromFilePath: song.filePath) ?? ""
        setCalls.append(SetCall(
            itemID: itemID,
            sourceUsername: source.username,
            desired: isFavorite
        ))
        let ordinal = setCalls.count
        startedWrites.insert(ordinal)
        writeStartWaiters.removeValue(forKey: ordinal)?.resume()
        if !releasedWrites.contains(ordinal) {
            await withCheckedContinuation { continuation in
                writeReleaseWaiters[ordinal] = continuation
            }
        }
        if cancelledWriteOrdinals.contains(ordinal) {
            throw CancellationError()
        }
        if failedWriteOrdinals.contains(ordinal) {
            throw FavoriteTestError.rejected
        }
        if isFavorite {
            serverItemIDs.insert(itemID)
        } else {
            serverItemIDs.remove(itemID)
        }
        return ServerFavoriteSnapshot(itemIDs: Array(serverItemIDs))
    }
}

@MainActor
private final class FavoriteSourcesFake: ServerFavoriteSourcesProviding {
    private var sourcesByID: [String: MusicSource]

    init(sources: [MusicSource]) {
        sourcesByID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
    }

    func source(id: String) -> MusicSource? {
        sourcesByID[id]
    }

    func replace(_ source: MusicSource) {
        sourcesByID[source.id] = source
    }
}

@MainActor
private final class FavoriteLibraryFake: ServerFavoriteLibraryManaging {
    private(set) var songs: [Song]
    var isLibraryLoaded = true
    /// 目录读不了:「这个源喜欢了哪些」答不出来(nil)。
    var likedStateUnreadable = false
    private var likedSongIDs = Set<String>()
    private(set) var errorMessages: [String] = []

    init(songs: [Song]) {
        self.songs = songs
    }

    func admitCollectionOnlySongs(_ incoming: [Song], sourceID: String, indexMaintenance: LibraryMaintenanceDisposition) {
        let existingIDs = Set(songs.map(\.id))
        songs += incoming.filter { $0.sourceID == sourceID && !existingIDs.contains($0.id) }
    }

    func setLocalLiked(_ songID: String, _ isLiked: Bool) {
        if isLiked {
            likedSongIDs.insert(songID)
        } else {
            likedSongIDs.remove(songID)
        }
    }

    func isLiked(songID: String) -> Bool {
        likedSongIDs.contains(songID)
    }

    func likedSongIDs(fromSourceID sourceID: String) -> [String]? {
        if likedStateUnreadable { return nil }
        return songs.filter { $0.sourceID == sourceID && isLiked(songID: $0.id) }.map(\.id)
    }

    func setLiked(songID: String, isLiked: Bool, propagatesServerMutation: Bool) {
        setLocalLiked(songID, isLiked)
    }

    func replaceLikedSongs(fromSourceID sourceID: String, with authoritativeSongIDs: [String]) {
        let sourceSongIDs = Set(songs.lazy.filter { $0.sourceID == sourceID }.map(\.id))
        likedSongIDs.subtract(sourceSongIDs)
        likedSongIDs.formUnion(authoritativeSongIDs)
    }

    func presentServerFavoriteError(_ message: String) {
        errorMessages.append(message)
    }
}

@MainActor
private final class FavoritePublisherFake: ServerFavoriteSurfacePublishing {
    func republishNowPlayingSurfaces() {}
}
