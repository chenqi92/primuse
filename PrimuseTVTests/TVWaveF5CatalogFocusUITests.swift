#if os(tvOS)
import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import PrimuseTV

@MainActor
final class TVWaveF5CatalogFocusUITests: XCTestCase {
    // MARK: - TV-41: canMutateLibrary guards & playServerSearchAlbumHit source validation

    func testLocalMutationsRespectCanMutateLibraryGuard() async throws {
        let env = try await Self.makeStoreFixture()
        defer { env.cleanup() }
        let store = env.store
        let existingPlaylist = env.library.createPlaylist(name: "Original")
        XCTAssertTrue(store.canMutateLibrary)

        // Simulate active snapshot apply -> canMutateLibrary becomes false.
        store.isApplyingSnapshot = true
        XCTAssertFalse(store.canMutateLibrary)

        store.removeSongsFromThisDevice([env.song.id])
        XCTAssertNotNil(env.library.song(id: env.song.id), "removeSongsFromThisDevice must be blocked when !canMutateLibrary")

        XCTAssertFalse(store.createPlaylist(named: "Blocked"))
        XCTAssertFalse(env.library.playlists.contains { $0.name == "Blocked" })

        store.addSongs([env.song.id], toPlaylist: existingPlaylist.id)
        XCTAssertTrue(env.library.playlistSongs(existingPlaylist.id).isEmpty)

        store.createPlaylist(named: "BlockedWithSongs", adding: [env.song.id])
        XCTAssertFalse(env.library.playlists.contains { $0.name == "BlockedWithSongs" })

        XCTAssertFalse(store.renamePlaylist(id: existingPlaylist.id, to: "Renamed"))
        XCTAssertEqual(env.library.playlist(id: existingPlaylist.id)?.name, "Original")

        store.isApplyingSnapshot = false
        XCTAssertTrue(store.canMutateLibrary)
        XCTAssertTrue(store.renamePlaylist(id: existingPlaylist.id, to: "Renamed"))
        XCTAssertEqual(env.library.playlist(id: existingPlaylist.id)?.name, "Renamed")
    }

    func testPlayServerSearchAlbumHitRejectsDisabledOrDeletedSource() async throws {
        let env = try await Self.makeStoreFixture()
        defer { env.cleanup() }
        let store = env.store
        let serverSource = MusicSource(
            id: "srv-\(UUID().uuidString)",
            name: "Navidrome",
            type: .navidrome,
            host: "127.0.0.1",
            isEnabled: false
        )
        try env.sources.addDurably(serverSource)
        let hit = ServerSearchAlbumHit(
            albumID: "alb-1",
            title: "Album",
            artistName: "Artist",
            sourceID: serverSource.id,
            sourceName: serverSource.name,
            sourceType: serverSource.type
        )
        let disabledResult = await store.playServerSearchAlbumHit(hit)
        XCTAssertFalse(disabledResult, "Disabled source must be rejected before fetching album tracks")

        try env.sources.updateDurably(serverSource.id) {
            $0.isEnabled = true
            $0.isDeleted = true
        }
        let deletedResult = await store.playServerSearchAlbumHit(hit)
        XCTAssertFalse(deletedResult, "Deleted source must be rejected before fetching album tracks")
    }

    // MARK: - TV-42: TVCatalogLookups stale-tag completion race & error revision bump

    func testCatalogLookupsRejectsStaleTagCompletionAndWakesObserversOnFailure() async throws {
        let env = try await Self.makeStoreFixture()
        defer { env.cleanup() }
        let lookups = TVCatalogLookups(library: env.library)

        // 1) Stale tag 1 completes AFTER newer tag 2: tag 2's value must win.
        let releaseTag1 = AsyncGate()
        let firstCall: String? = lookups.lookupForTesting(.likedAlbums, tag: 1) { _ in
            await releaseTag1.wait()
            return "stale-tag-1"
        }
        XCTAssertNil(firstCall)
        XCTAssertTrue(lookups.isReading(.likedAlbums))

        let secondCall: String? = lookups.lookupForTesting(.likedAlbums, tag: 2) { _ in
            return "fresh-tag-2"
        }
        XCTAssertNil(secondCall)

        let deadline = ContinuousClock.now + .seconds(2)
        while lookups.lastAnswer(.likedAlbums) as String? != "fresh-tag-2", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(lookups.lastAnswer(.likedAlbums), "fresh-tag-2")

        // Now allow stale tag 1 to finish and verify it does NOT overwrite tag 2.
        await releaseTag1.open()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(lookups.lastAnswer(.likedAlbums), "fresh-tag-2")

        // 2) Failure path clears isReading and bumps the key's token revision.
        enum TestLookupError: Error { case boom }
        let revBefore = lookups.tokenRevisionForTesting(.likedArtists)
        let failingCall: String? = lookups.lookupForTesting(.likedArtists, tag: 1) { _ in
            throw TestLookupError.boom
        }
        XCTAssertNil(failingCall)

        let failDeadline = ContinuousClock.now + .seconds(2)
        while lookups.isReading(.likedArtists), ContinuousClock.now < failDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertFalse(lookups.isReading(.likedArtists))
        XCTAssertGreaterThan(lookups.tokenRevisionForTesting(.likedArtists), revBefore)
    }

    // MARK: - TV-43: Folder rescan & incremental scan pruning honors deletion confirmation policy

    func testScanPruningPlanAppliesDeletionConfirmationOnFolderRescanAndPreservesOutsideEvidence() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TVFolderPrune-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let sourceID = "smb-prune-\(UUID().uuidString)"
        let folderASongs = (1...6).map { index in
            Song(
                id: "a-\(index)",
                title: "A\(index)",
                duration: 180,
                fileFormat: .flac,
                filePath: "/Music/AlbumA/track\(index).flac",
                sourceID: sourceID
            )
        }
        let folderBSongs = (1...2).map { index in
            Song(
                id: "b-\(index)",
                title: "B\(index)",
                duration: 180,
                fileFormat: .flac,
                filePath: "/Music/AlbumB/track\(index).flac",
                sourceID: sourceID
            )
        }
        let library = MusicLibrary(storageDirectory: directory)
        library.addSongs(folderASongs + folderBSongs)
        await library.waitForPendingIndex()
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)

        let evidenceURL = directory.appendingPathComponent("missing.json")
        let initialEvidence = TVStore.ScanDeletionEvidence(
            connectionIdentity: "smb://nas.local/music",
            roots: ["/Music"],
            missingCounts: ["b-1": 1]
        )
        initialEvidence.save(to: evidenceURL)

        // Scan 1: /Music/AlbumA transiently returns empty listing under .confirmFirst -> held, not deleted!
        let firstPlan = try TVStore.scanPruningPlan(
            [],
            sourceID: sourceID,
            catalog: catalog,
            folders: ["/Music/AlbumA"],
            retained: [],
            tracked: [],
            mode: .confirmFirst,
            connection: "smb://nas.local/music",
            roots: ["/Music/AlbumA"],
            evidenceURL: evidenceURL
        )
        XCTAssertEqual(firstPlan.removalCount, 0, "Transient empty folder rescan must not wipe songs on first miss")
        XCTAssertNotNil(firstPlan.hold)
        XCTAssertEqual(firstPlan.hold?.songCount, 6)
        XCTAssertTrue(folderASongs.allSatisfy { firstPlan.kept.contains($0.id) })
        XCTAssertTrue(folderBSongs.allSatisfy { firstPlan.kept.contains($0.id) })
        // Outside folder's missing evidence is preserved, and roots stay ["/Music"].
        let savedEvidence = try XCTUnwrap(firstPlan.evidence)
        XCTAssertEqual(savedEvidence.roots, ["/Music"])
        XCTAssertEqual(savedEvidence.missingCounts["b-1"], 1)
        XCTAssertEqual(savedEvidence.missingCounts["a-1"], 1)
        savedEvidence.save(to: evidenceURL)

        // Scan 2: /Music/AlbumA is STILL empty -> reaches 2 witnesses and confirms deletion.
        let secondPlan = try TVStore.scanPruningPlan(
            [],
            sourceID: sourceID,
            catalog: catalog,
            folders: ["/Music/AlbumA"],
            retained: [],
            tracked: [],
            mode: .confirmFirst,
            connection: "smb://nas.local/music",
            roots: ["/Music/AlbumA"],
            evidenceURL: evidenceURL
        )
        XCTAssertEqual(secondPlan.removalCount, 6)
        XCTAssertNil(secondPlan.hold)
        XCTAssertTrue(folderBSongs.allSatisfy { secondPlan.kept.contains($0.id) })
        let secondEvidence = try XCTUnwrap(secondPlan.evidence)
        XCTAssertEqual(secondEvidence.missingCounts, ["b-1": 1], "Confirmed-deleted tracks must not remain in missingCounts")
        XCTAssertFalse(
            TVStore.shouldApplyScanDeletionHold(folders: ["/Music/AlbumA"], hold: secondPlan.hold, evidence: secondEvidence),
            "Existing hold must stay when unresolved outside missing counts remain"
        )

        // Fresh folder rescan (no prior missing.json) uses source's full scannedDirectories as roots so a
        // subsequent full scan carries over witness counts, and resolving the hold clears the banner.
        try? FileManager.default.removeItem(at: evidenceURL)
        let evidenceRoots = TVStore.scanEvidenceRoots(
            isCompleteListing: false,
            folder: "/Music/AlbumA",
            mode: .full,
            previousScannedDirectories: ["/Music"],
            scannedDirectories: ["/Music/AlbumA"],
            sourceType: .smb,
            normalizedRoots: ["/Music/AlbumA"]
        )
        XCTAssertEqual(evidenceRoots, ["/Music"])

        let freshFolderPlan = try TVStore.scanPruningPlan(
            [],
            sourceID: sourceID,
            catalog: catalog,
            folders: ["/Music/AlbumA"],
            retained: [],
            tracked: [],
            mode: .confirmFirst,
            connection: "smb://nas.local/music",
            roots: evidenceRoots,
            evidenceURL: evidenceURL
        )
        XCTAssertEqual(freshFolderPlan.removalCount, 0)
        XCTAssertNotNil(freshFolderPlan.hold)
        let freshEvidence = try XCTUnwrap(freshFolderPlan.evidence)
        XCTAssertEqual(freshEvidence.roots, ["/Music"])
        XCTAssertTrue(TVStore.shouldApplyScanDeletionHold(
            folders: ["/Music/AlbumA"], hold: freshFolderPlan.hold, evidence: freshEvidence
        ))
        freshEvidence.save(to: evidenceURL)

        // Recovery on folder rescan 2 clears the stale hold when no outside missing counts remain.
        let recoveredFolderPlan = try TVStore.scanPruningPlan(
            folderASongs,
            sourceID: sourceID,
            catalog: catalog,
            folders: ["/Music/AlbumA"],
            retained: [],
            tracked: [],
            mode: .confirmFirst,
            connection: "smb://nas.local/music",
            roots: evidenceRoots,
            evidenceURL: evidenceURL
        )
        XCTAssertEqual(recoveredFolderPlan.removalCount, 0)
        XCTAssertNil(recoveredFolderPlan.hold)
        let recoveredEvidence = try XCTUnwrap(recoveredFolderPlan.evidence)
        XCTAssertTrue(recoveredEvidence.missingCounts.isEmpty)
        XCTAssertTrue(
            TVStore.shouldApplyScanDeletionHold(folders: ["/Music/AlbumA"], hold: nil, evidence: recoveredEvidence),
            "Resolving the only held folder by recovery must clear catalogDeletionHolds"
        )

        // Confirmed deletion on folder rescan 2 (without outside evidence) also clears the stale hold.
        freshEvidence.save(to: evidenceURL)
        let confirmedFolderPlan = try TVStore.scanPruningPlan(
            [],
            sourceID: sourceID,
            catalog: catalog,
            folders: ["/Music/AlbumA"],
            retained: [],
            tracked: [],
            mode: .confirmFirst,
            connection: "smb://nas.local/music",
            roots: evidenceRoots,
            evidenceURL: evidenceURL
        )
        XCTAssertEqual(confirmedFolderPlan.removalCount, 6)
        XCTAssertNil(confirmedFolderPlan.hold)
        let confirmedEvidence = try XCTUnwrap(confirmedFolderPlan.evidence)
        XCTAssertTrue(confirmedEvidence.missingCounts.isEmpty)
        XCTAssertTrue(
            TVStore.shouldApplyScanDeletionHold(folders: ["/Music/AlbumA"], hold: nil, evidence: confirmedEvidence),
            "Resolving the only held folder by confirmed deletion must clear catalogDeletionHolds"
        )

        // Follow-up full scan carries over the fresh folder rescan's witness count (1 + 1 = 2 -> confirmed).
        freshEvidence.save(to: evidenceURL)
        let followUpFullPlan = try TVStore.scanPruningPlan(
            folderBSongs,
            sourceID: sourceID,
            catalog: catalog,
            folders: nil,
            retained: [],
            tracked: [],
            mode: .confirmFirst,
            connection: "smb://nas.local/music",
            roots: ["/Music"],
            evidenceURL: evidenceURL
        )
        XCTAssertEqual(followUpFullPlan.removalCount, 6, "Full scan must carry over witness counts saved by a fresh folder rescan")
        XCTAssertNil(followUpFullPlan.hold)

        // Immediate mode deletes on scan 1 without holding.
        try? FileManager.default.removeItem(at: evidenceURL)
        let immediatePlan = try TVStore.scanPruningPlan(
            [],
            sourceID: sourceID,
            catalog: catalog,
            folders: ["/Music/AlbumA"],
            retained: [],
            tracked: [],
            mode: .immediate,
            connection: "smb://nas.local/music",
            roots: evidenceRoots,
            evidenceURL: evidenceURL
        )
        XCTAssertEqual(immediatePlan.removalCount, 6)
        XCTAssertNil(immediatePlan.hold)
    }

    // MARK: - TV-44: Bounded artwork negative & refresh tracking maps

    func testArtworkNegativeAndRefreshMapsStayBoundedAndClear() async {
        let loader = TVArtworkLoader()
        let overflowCount = TVArtworkLoader.maximumNegativeEntries + 150
        for index in 0..<overflowCount {
            await loader.markTemporarilyNegative("missing-\(index)")
        }
        let trackedNegatives = await loader.negativeEntryCountForTesting()
        XCTAssertLessThanOrEqual(trackedNegatives, TVArtworkLoader.maximumNegativeEntries)

        let refresh = TVArtworkRefresh()
        let refreshOverflow = TVArtworkRefresh.maximumTrackedEntries + 100
        refresh.refresh((0..<refreshOverflow).map { "art-\($0)" })
        XCTAssertLessThanOrEqual(refresh.trackedCountForTesting, TVArtworkRefresh.maximumTrackedEntries)
        refresh.clear()
        XCTAssertEqual(refresh.trackedCountForTesting, 0)
    }

    // MARK: - TV-53 & TV-54: Animation activity gate & periodic interval calculation

    func testAnimationActivityPolicyPausesWhenBackgroundedOccludedOrReducedMotion() {
        XCTAssertTrue(TVAnimationActivityPolicy.shouldAnimate(
            isEnabled: true, reduceMotion: false, scenePhase: .active, isOccluded: false
        ))
        XCTAssertFalse(TVAnimationActivityPolicy.shouldAnimate(
            isEnabled: true, reduceMotion: false, scenePhase: .background, isOccluded: false
        ))
        XCTAssertFalse(TVAnimationActivityPolicy.shouldAnimate(
            isEnabled: true, reduceMotion: false, scenePhase: .inactive, isOccluded: false
        ))
        XCTAssertFalse(TVAnimationActivityPolicy.shouldAnimate(
            isEnabled: true, reduceMotion: false, scenePhase: .active, isOccluded: true
        ))
        XCTAssertFalse(TVAnimationActivityPolicy.shouldAnimate(
            isEnabled: true, reduceMotion: true, scenePhase: .active, isOccluded: false
        ))
        XCTAssertFalse(TVAnimationActivityPolicy.shouldAnimate(
            isEnabled: false, reduceMotion: false, scenePhase: .active, isOccluded: false
        ))

        XCTAssertEqual(TVAnimationActivityPolicy.remainingInterval(interval: 900, elapsed: 300), 600, accuracy: 0.001)
        XCTAssertEqual(TVAnimationActivityPolicy.remainingInterval(interval: 900, elapsed: 1_200), 0, accuracy: 0.001)
        XCTAssertEqual(TVAnimationActivityPolicy.remainingInterval(interval: 900, elapsed: -50), 900, accuracy: 0.001)

        // TV-54: Expanded Recommendations cover stays active even though modal presentation sets canRotate = false.
        let recID = TVHomePage.recommendations.id
        XCTAssertTrue(TVAnimationActivityPolicy.isHomeRecommendationClockActive(
            scenePhase: .active, canRotate: true, isPlayerPresented: false,
            activeHomePageID: nil, recommendationsPageID: recID, hasBlockingModal: false
        ))
        XCTAssertTrue(TVAnimationActivityPolicy.isHomeRecommendationClockActive(
            scenePhase: .active, canRotate: false, isPlayerPresented: false,
            activeHomePageID: recID, recommendationsPageID: recID, hasBlockingModal: false
        ))
        XCTAssertFalse(TVAnimationActivityPolicy.isHomeRecommendationClockActive(
            scenePhase: .active, canRotate: false, isPlayerPresented: false,
            activeHomePageID: TVHomePage.genres.id, recommendationsPageID: recID, hasBlockingModal: false
        ))
        XCTAssertFalse(TVAnimationActivityPolicy.isHomeRecommendationClockActive(
            scenePhase: .active, canRotate: false, isPlayerPresented: true,
            activeHomePageID: recID, recommendationsPageID: recID, hasBlockingModal: false
        ))
        XCTAssertFalse(TVAnimationActivityPolicy.isHomeRecommendationClockActive(
            scenePhase: .active, canRotate: false, isPlayerPresented: false,
            activeHomePageID: recID, recommendationsPageID: recID, hasBlockingModal: true
        ))
        XCTAssertFalse(TVAnimationActivityPolicy.isHomeRecommendationClockActive(
            scenePhase: .background, canRotate: false, isPlayerPresented: false,
            activeHomePageID: recID, recommendationsPageID: recID, hasBlockingModal: false
        ))
        XCTAssertFalse(TVAnimationActivityPolicy.isHomeRecommendationClockActive(
            scenePhase: .active, canRotate: false, isPlayerPresented: false,
            activeHomePageID: nil, recommendationsPageID: recID, hasBlockingModal: false
        ))
    }

    // MARK: - TV-55: Focused kineticScene chip stays visible during quick Up navigation

    func testImmersiveStyleChipKeepsFocusedKineticSceneVisible() {
        let kept = TVImmersiveStyleChip.visible(
            previewed: .native,
            focused: nil,
            focusedChip: .kineticScene,
            rotation: .off,
            screenIdle: .system
        )
        XCTAssertTrue(kept.contains(.kineticScene), "Focused .kineticScene chip must not be removed under animation")

        let hidden = TVImmersiveStyleChip.visible(
            previewed: .native,
            focused: nil,
            focusedChip: .frameRate,
            rotation: .off,
            screenIdle: .system
        )
        XCTAssertFalse(hidden.contains(.kineticScene))
    }

    // MARK: - TV-57: ScanFlow exit steps up when in subfolder

    func testScanFlowExitStepsUpWhenInSubfolderAndDismissesAtRootOrWhileScanning() {
        XCTAssertEqual(
            TVScanProgressPresentationPolicy.exitAction(started: false, hasParentPaths: true),
            .stepUp
        )
        XCTAssertEqual(
            TVScanProgressPresentationPolicy.exitAction(started: false, hasParentPaths: false),
            .dismiss
        )
        XCTAssertEqual(
            TVScanProgressPresentationPolicy.exitAction(started: true, hasParentPaths: true),
            .dismiss
        )
    }

    // MARK: - TV-58: Sources modal cleanup on disappear

    func testSourcesModalActivityCleanupResetsOnlyWhenModalWasActive() {
        XCTAssertEqual(TVAnimationActivityPolicy.modalActivityOnDisappear(activePresentationCount: 1), false)
        XCTAssertEqual(TVAnimationActivityPolicy.modalActivityOnDisappear(activePresentationCount: 2), false)
        XCTAssertNil(TVAnimationActivityPolicy.modalActivityOnDisappear(activePresentationCount: 0))
    }

    // MARK: - TV-59: Paged album wall Up navigation targets page arrow when sections are empty

    func testPagedAlbumWallUpNavigationTargetsReachableArrowWhenSectionsEmpty() {
        XCTAssertEqual(
            TVPagedAlbumWall.upNavigationTargetArrow(page: 0, pageCount: 4, hasSections: false),
            .next
        )
        XCTAssertEqual(
            TVPagedAlbumWall.upNavigationTargetArrow(page: 2, pageCount: 4, hasSections: false),
            .previous
        )
        XCTAssertNil(
            TVPagedAlbumWall.upNavigationTargetArrow(page: 0, pageCount: 1, hasSections: false)
        )
        XCTAssertNil(
            TVPagedAlbumWall.upNavigationTargetArrow(page: 0, pageCount: 4, hasSections: true)
        )
    }

    // MARK: - Helpers

    private actor AsyncGate {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if opened { return }
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }

        func open() {
            opened = true
            let pending = waiters
            waiters.removeAll()
            for continuation in pending {
                continuation.resume()
            }
        }
    }

    @MainActor
    private struct StoreFixture {
        let directory: URL
        let defaultsName: String
        let defaults: UserDefaults
        let sources: SourcesStore
        let library: MusicLibrary
        let store: TVStore
        let song: Song

        func cleanup() {
            store.engine.stop()
            defaults.removePersistentDomain(forName: defaultsName)
        }
    }

    private static func makeStoreFixture() async throws -> StoreFixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TVWaveF5UI-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = directory.lastPathComponent
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let sources = SourcesStore(storageDirectoryURL: directory)
        let source = MusicSource(id: "src-\(UUID().uuidString)", name: "Fixture", type: .local)
        try sources.addDurably(source)
        let song = Song(
            id: "song-\(UUID().uuidString)",
            title: "Sample",
            albumTitle: "Album",
            artistName: "Artist",
            duration: 180,
            fileFormat: .wav,
            filePath: "/Sample.wav",
            sourceID: source.id
        )
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        library.addSongs([song])
        await library.waitForPendingIndex()
        let store = TVStore(
            sourcesStore: sources,
            library: library,
            defaults: defaults,
            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        )
        store.reload(reloadLibrary: false, migrateLegacyIDs: false)
        return StoreFixture(
            directory: directory,
            defaultsName: defaultsName,
            defaults: defaults,
            sources: sources,
            library: library,
            store: store,
            song: song
        )
    }
}
#endif
