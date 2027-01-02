import AppKit
import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class NowPlayingSheetsAndRateTests: XCTestCase {
    private var librariesToCleanUp: [MusicLibrary] = []
    private var directoriesToCleanUp: [URL] = []

    override func tearDown() async throws {
        for library in librariesToCleanUp {
            await library.stopCatalogMirror()
        }
        librariesToCleanUp.removeAll()
        for directory in directoriesToCleanUp {
            try? FileManager.default.removeItem(at: directory)
        }
        directoriesToCleanUp.removeAll()
        try await super.tearDown()
    }

    private func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        directoriesToCleanUp.append(dir)
        return dir
    }

    private func makeIsolatedPlayer(directory: URL, library: MusicLibrary? = nil) -> AudioPlayerService {
        let suite = "NowPlayingSheetsAndRateTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        return AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
    }

    private func makeSong(
        id: String,
        title: String = "Track",
        genre: String? = nil,
        sourceID: String = "test-source",
        coverRef: String? = nil
    ) -> Song {
        var song = Song(
            id: id,
            title: title,
            albumTitle: "Album",
            artistName: "Artist",
            duration: 180,
            fileFormat: .flac,
            filePath: "/\(id).flac",
            sourceID: sourceID
        )
        song.genre = genre
        song.coverArtFileName = coverRef
        return song
    }

    // MARK: - NP-P2-1 & NP-P3-2: Ambient halo & interlude dots visibility gating

    func testAmbientSidePaneHaloAndInterludeDotsStopWhenSurfaceHiddenOrInactive() {
        XCTAssertTrue(AmbientNowPlayingSidePane.shouldAnimateHalo(
            isPlaying: true, reduceMotion: false, isRenderingVisible: true, isSceneActive: true
        ))
        XCTAssertFalse(AmbientNowPlayingSidePane.shouldAnimateHalo(
            isPlaying: true, reduceMotion: false, isRenderingVisible: false, isSceneActive: true
        ))
        XCTAssertFalse(AmbientNowPlayingSidePane.shouldAnimateHalo(
            isPlaying: true, reduceMotion: false, isRenderingVisible: true, isSceneActive: false
        ))
        XCTAssertFalse(AmbientNowPlayingSidePane.shouldAnimateHalo(
            isPlaying: true, reduceMotion: true, isRenderingVisible: true, isSceneActive: true
        ))
        XCTAssertFalse(AmbientNowPlayingSidePane.shouldAnimateHalo(
            isPlaying: false, reduceMotion: false, isRenderingVisible: true, isSceneActive: true
        ))

        var providerFlag = false
        let dots = LyricInterludeDots(
            isActive: true,
            isPlaying: true,
            isSceneActive: true,
            isSceneActiveProvider: { providerFlag },
            phase: { .idle },
            tint: .white,
            restingOpacity: 0.2
        )
        XCTAssertFalse(dots.effectiveSceneActive)
        XCTAssertFalse(LyricInterludeDots.shouldAnimate(
            isActive: true, sceneActive: dots.effectiveSceneActive, isPlaying: true, reduceMotion: false
        ))
        providerFlag = true
        XCTAssertTrue(dots.effectiveSceneActive)
        XCTAssertTrue(LyricInterludeDots.shouldAnimate(
            isActive: true, sceneActive: dots.effectiveSceneActive, isPlaying: true, reduceMotion: false
        ))
    }

    // MARK: - NP-P2-2: ImmersiveKineticMetalView dismantleNSView teardown

    func testImmersiveKineticMetalViewDismantlePausesViewAndClearsDelegateAndRenderer() {
        let state = ImmersiveKineticSceneBackdrop.verifyMacDismantleTeardown()
        XCTAssertTrue(state.isPaused)
        XCTAssertFalse(state.hasDelegate)
        XCTAssertFalse(state.hasRendererView)
    }

    // MARK: - NP-P2-4: SpokenWordContentsView manage-chapters scoping & macOS list background

    func testSpokenWordContentsScopesManageChaptersAndKeepsMacListBackgroundHidden() {
        let audiobookTrack = makeSong(id: "book-ch1", genre: "Audiobook")
        let rssEpisode = PodcastPlaybackSong.song(
            for: PodcastEpisode(
                id: "ep-1",
                showID: "show-1",
                guid: "guid-1",
                title: "Episode 1",
                enclosureURL: URL(string: "https://example.com/ep1.mp3")!,
                firstSeenAt: Date(timeIntervalSince1970: 0)
            ),
            show: PodcastShow(
                id: "show-1",
                feedURL: URL(string: "https://example.com/feed.xml")!,
                title: "Show",
                subscribedAt: Date(timeIntervalSince1970: 0)
            )
        )

        XCTAssertTrue(SpokenWordContentsView.showsManageChaptersButton(tab: .contents, currentSong: audiobookTrack))
        XCTAssertFalse(SpokenWordContentsView.showsManageChaptersButton(tab: .bookmarks, currentSong: audiobookTrack))
        XCTAssertFalse(SpokenWordContentsView.showsManageChaptersButton(tab: .text, currentSong: audiobookTrack))
        XCTAssertFalse(SpokenWordContentsView.showsManageChaptersButton(tab: .notes, currentSong: audiobookTrack))
        XCTAssertFalse(SpokenWordContentsView.showsManageChaptersButton(tab: .upNext, currentSong: audiobookTrack))
        XCTAssertFalse(SpokenWordContentsView.showsManageChaptersButton(tab: .contents, currentSong: rssEpisode))
        XCTAssertFalse(SpokenWordContentsView.showsManageChaptersButton(tab: .contents, currentSong: nil))

        XCTAssertEqual(SpokenWordContentsView.listScrollContentBackgroundVisibility(isSheet: true), .hidden)
        XCTAssertEqual(SpokenWordContentsView.listScrollContentBackgroundVisibility(isSheet: false), .hidden)
    }

    // MARK: - NP-P2-5 & NP-P2-6: Podcast sheet close & spoken-word audio effects bounded popover

    func testPodcastSheetAndSpokenWordAudioEffectsPopoverWireCloseAndHeightBounds() {
        XCTAssertEqual(SpokenWordAudioEffectsSheet.macPopoverMaxHeight(visibleScreenHeight: 380), 320)
        XCTAssertEqual(SpokenWordAudioEffectsSheet.macPopoverMaxHeight(visibleScreenHeight: 600), 480)
        XCTAssertEqual(SpokenWordAudioEffectsSheet.macPopoverMaxHeight(visibleScreenHeight: 1_080), 540)

        var didCloseEffects = false
        let effectsHost = NSHostingView(
            rootView: SpokenWordAudioEffectsSheet(onClose: { didCloseEffects = true })
                .applyPrimuseEnvironments()
        )
        effectsHost.frame = NSRect(x: 0, y: 0, width: 340, height: 360)
        effectsHost.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(effectsHost.fittingSize.height, 540)
        XCTAssertFalse(didCloseEffects)

        var didClosePodcast = false
        let podcastHost = NSHostingView(
            rootView: NowPlayingPodcastSheet(target: .episode("missing-ep"), onClose: { didClosePodcast = true })
                .applyPrimuseEnvironments()
        )
        podcastHost.frame = NSRect(x: 0, y: 0, width: 480, height: 560)
        podcastHost.layoutSubtreeIfNeeded()
        XCTAssertFalse(didClosePodcast)
    }

    // MARK: - NP-P2-7: SongInfoSheet similar-songs spoken-word filter & currentSong tag sync

    func testSongInfoSheetHidesSimilarSongsForSpokenWordAndSyncsCurrentSongOnTagSave() throws {
        let dir = try makeTempDirectory(prefix: "SongInfoTagSync")
        let player = makeIsolatedPlayer(directory: dir)

        let musicSong = makeSong(id: "music-1", title: "Original Title", genre: "Rock", coverRef: "old-cover.jpg")
        let audiobookSong = makeSong(id: "book-1", title: "Chapter 1", genre: "Audiobook")
        let rssEpisode = PodcastPlaybackSong.song(
            for: PodcastEpisode(
                id: "ep-99",
                showID: "show-99",
                guid: "guid-99",
                title: "Podcast Episode",
                enclosureURL: URL(string: "https://example.com/ep99.mp3")!,
                firstSeenAt: Date(timeIntervalSince1970: 0)
            ),
            show: PodcastShow(
                id: "show-99",
                feedURL: URL(string: "https://example.com/feed.xml")!,
                title: "Podcast",
                subscribedAt: Date(timeIntervalSince1970: 0)
            )
        )

        XCTAssertTrue(SongInfoSheet.showsSimilarSongs(for: musicSong))
        XCTAssertFalse(SongInfoSheet.showsSimilarSongs(for: audiobookSong))
        XCTAssertFalse(SongInfoSheet.showsSimilarSongs(for: rssEpisode))

        player.currentSong = musicSong
        let initialCoverRevision = player.coverRevision

        var updated = musicSong
        updated.title = "Edited Title"
        updated.coverArtFileName = "new-cover.jpg"

        SongInfoSheet.syncUpdatedSongAfterTagSave(updated, original: musicSong, player: player)
        XCTAssertEqual(player.currentSong?.title, "Edited Title")
        XCTAssertEqual(player.currentSong?.coverArtFileName, "new-cover.jpg")
        XCTAssertGreaterThan(player.coverRevision, initialCoverRevision)

        let revisionAfterCurrent = player.coverRevision
        var otherUpdated = makeSong(id: "other-2", title: "Other Edited")
        otherUpdated.artistName = "Other Artist"
        SongInfoSheet.syncUpdatedSongAfterTagSave(otherUpdated, original: otherUpdated, player: player)
        XCTAssertEqual(player.currentSong?.id, musicSong.id)
        XCTAssertEqual(player.coverRevision, revisionAfterCurrent)
    }

    // MARK: - NP-P2-8: Command-Return save shortcuts & draft-backed ScrapeMacScopeDraft rollback

    func testScrapeAndLyricCommentSaveShortcutsUseCommandReturnAndScopeDraftRollsBackOnCancel() {
        let expected = KeyboardShortcut(.return, modifiers: .command)
        XCTAssertEqual(ScrapeOptionsView.macSaveShortcut, expected)
        XCTAssertEqual(LyricLineCommentsSheet.macSaveShortcut, expected)
        XCTAssertNotEqual(ScrapeOptionsView.macSaveShortcut, .defaultAction)
        XCTAssertNotEqual(LyricLineCommentsSheet.macSaveShortcut, .defaultAction)

        var draft = ScrapeMacScopeDraft()
        draft.syncLoaded(parts: [.metadata, .cover], searchLimit: 20)
        XCTAssertEqual(draft.parts, [.metadata, .cover])
        XCTAssertEqual(draft.searchLimit, 20)

        // Mutate in macScopeBar, then reject discard alert -> restores previous active search scope
        draft.setPart(.lyrics, enabled: true)
        draft.setSearchLimit(50)
        XCTAssertEqual(draft.parts, [.metadata, .cover, .lyrics])
        XCTAssertEqual(draft.searchLimit, 50)
        draft.restore(parts: [.metadata, .cover], searchLimit: 20)
        XCTAssertEqual(draft.parts, [.metadata, .cover])
        XCTAssertEqual(draft.searchLimit, 20)

        // Mutate again, then cancel window -> rolls back to initially committed settings
        draft.setPart(.cover, enabled: false)
        draft.setSearchLimit(100)
        let rolledBack = draft.rollbackToCommitted()
        XCTAssertEqual(rolledBack.parts, [.metadata, .cover])
        XCTAssertEqual(rolledBack.searchLimit, 20)
        XCTAssertEqual(draft.parts, [.metadata, .cover])

        // Commit on save -> updates committed baseline
        draft.setPart(.lyrics, enabled: true)
        draft.setSearchLimit(30)
        let committed = draft.commit()
        XCTAssertEqual(committed.parts, [.metadata, .cover, .lyrics])
        XCTAssertEqual(committed.searchLimit, 30)
        XCTAssertEqual(draft.rollbackToCommitted().searchLimit, 30)
    }

    // MARK: - NP-P2-9: SongCommentsSession bounded pagination & memoized visibleSections

    func testSongCommentsSessionCapsPaginationAndMemoizesFilteredSectionsByRevision() {
        let suite = "SongCommentsMemoTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let moderation = SongCommentModerationStore(defaults: defaults)

        let session = SongCommentsSession()
        let hot = [
            SongCommentItem(id: "c-1", authorName: "Alice", authorID: "u-1", content: "Hot 1"),
            SongCommentItem(id: "c-2", authorName: "Bob", authorID: "u-2", content: "Hot 2"),
        ]
        let initialRegular = (1...300).map { idx in
            SongCommentItem(id: "c-\(idx)", authorName: "User \(idx)", authorID: "u-\(idx)", content: "Comment \(idx)")
        }
        session.adoptFirstPage(hot: hot, regular: initialRegular, serverHasMore: true)
        XCTAssertTrue(session.hasMore)

        let first = session.visibleSections(using: moderation)
        XCTAssertEqual(first.hot.count, 2)
        // c-1 and c-2 are deduplicated from regular when sort == .hot
        XCTAssertEqual(first.regular.count, 298)
        XCTAssertEqual(session.visibleSectionsComputeCount, 1)

        // Repeated calls without content/sort/moderation change hit O(1) cache
        let second = session.visibleSections(using: moderation)
        XCTAssertEqual(second.regular.count, 298)
        XCTAssertEqual(session.visibleSectionsComputeCount, 1)

        // Moderation change invalidates cache key and recomputes once
        moderation.hideComment(id: "c-3")
        let afterHide = session.visibleSections(using: moderation)
        XCTAssertEqual(afterHide.regular.count, 297)
        XCTAssertEqual(session.visibleSectionsComputeCount, 2)
        _ = session.visibleSections(using: moderation)
        XCTAssertEqual(session.visibleSectionsComputeCount, 2)

        // Sort change invalidates cache key
        session.sort = .latest
        let latest = session.visibleSections(using: moderation)
        XCTAssertTrue(latest.hot.isEmpty)
        XCTAssertEqual(latest.regular.count, 299)
        XCTAssertEqual(session.visibleSectionsComputeCount, 3)

        // Appending 300 more items caps total regular comments at maxCachedComments (500) and stops hasMore
        let page2 = (301...600).map { idx in
            SongCommentItem(id: "c-\(idx)", authorName: "User \(idx)", authorID: "u-\(idx)", content: "Comment \(idx)")
        }
        session.appendPage(page2, serverHasMore: false)
        XCTAssertEqual(session.comments.count, SongCommentsSession.maxCachedComments)
        XCTAssertFalse(session.hasMore)
        XCTAssertTrue(session.stoppedAtLimit, "The list must not claim to show every comment when some were left out")

        // A short thread that really ended is not "stopped at the limit"
        session.adoptFirstPage(hot: hot, regular: Array(initialRegular.prefix(20)), serverHasMore: true)
        session.appendPage(Array(initialRegular[20..<40]), serverHasMore: false)
        XCTAssertEqual(session.comments.count, 40)
        XCTAssertFalse(session.hasMore)
        XCTAssertFalse(session.stoppedAtLimit)
    }

    // MARK: - NP-P2-10: MacCascadingMenuCoordinator passes Escape through active NSTextView

    func testCascadingMenuCoordinatorPassesEscapeThroughActiveTextViewBeforeClosingSubmenu() {
        let rootWindow = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 260, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let anchorView = NSView(frame: NSRect(x: 8, y: 200, width: 244, height: 28))
        rootWindow.contentView?.addSubview(anchorView)
        defer { rootWindow.orderOut(nil) }

        let coordinator = MacCascadingMenuCoordinator()
        defer { coordinator.closeAll() }
        coordinator.attachRoot(window: rootWindow, onDismissRoot: nil)
        coordinator.openSubmenuImmediately(id: "lyricsDisplay", level: 0, anchorView: anchorView, colorScheme: .dark) {
            Text("Transcript Offset").frame(width: 220, height: 80)
        }
        XCTAssertEqual(coordinator.openLevelCount, 1)

        let inlineEditor = NSTextView(frame: NSRect(x: 0, y: 0, width: 80, height: 22))
        XCTAssertTrue(MacCascadingMenuCoordinator.shouldPassEscapeThrough(
            keyWindowFirstResponder: inlineEditor,
            eventWindowFirstResponder: nil
        ))
        XCTAssertFalse(coordinator.handleKeyDown(
            keyCode: 53,
            keyWindowFirstResponder: nil,
            eventWindowFirstResponder: inlineEditor
        ))
        XCTAssertEqual(coordinator.openLevelCount, 1, "Submenu must stay open while NSTextView handles Escape")

        // Once inline text editing ends (firstResponder is no longer NSTextView), Escape closes the submenu
        XCTAssertTrue(coordinator.handleKeyDown(
            keyCode: 53,
            keyWindowFirstResponder: rootWindow,
            eventWindowFirstResponder: rootWindow
        ))
        XCTAssertEqual(coordinator.openLevelCount, 0)
    }

    // MARK: - NP-P2-11 & NP-P3-2: Deferred MoreMenu lyrics-cache check & transcript import phase

    func testMoreMenuDefersLyricsCacheLookupUntilMenuShownAndHidesCancelWhenImportDone() {
        let state = PlayerMoreMenuTransientState()

        // Menu closed across multiple track changes -> zero lookups scheduled
        XCTAssertNil(state.prepareLyricsCacheRefresh(songID: "song-1", isMenuShown: false))
        XCTAssertNil(state.prepareLyricsCacheRefresh(songID: "song-2", isMenuShown: false))
        XCTAssertEqual(state.transcriptCacheLookupCount, 0)

        // Opening menu schedules lookup for current song once
        XCTAssertEqual(state.prepareLyricsCacheRefresh(songID: "song-2", isMenuShown: true), "song-2")
        state.recordLyricsCacheResult(hasTranscript: true, forSongID: "song-2")
        XCTAssertEqual(state.currentHasTranscript, true)
        XCTAssertEqual(state.transcriptCacheLookupCount, 1)
        XCTAssertNil(state.prepareLyricsCacheRefresh(songID: "song-2", isMenuShown: true))

        // Background lyrics notification while menu is closed invalidates cached songID without immediate lookup
        state.invalidateLyricsCache(forSongID: "song-2")
        XCTAssertNil(state.prepareLyricsCacheRefresh(songID: "song-2", isMenuShown: false))
        XCTAssertEqual(state.prepareLyricsCacheRefresh(songID: "song-2", isMenuShown: true), "song-2")

        // SpokenTranscriptImportPhase hides cancel button only in .done phase
        XCTAssertFalse(SpokenTranscriptImportPhase.choosing.hidesCancelButton)
        XCTAssertFalse(SpokenTranscriptImportPhase.reading.hidesCancelButton)
        XCTAssertFalse(SpokenTranscriptImportPhase.importing.hidesCancelButton)
        XCTAssertFalse(SpokenTranscriptImportPhase.review(.init(rows: [], skipped: [])).hidesCancelButton)
        XCTAssertTrue(SpokenTranscriptImportPhase.done(.init(imported: 3, failed: [])).hidesCancelButton)
    }

    // MARK: - AUD-P2-5: MacPlaybackRatePanel excludes DLNA casting mode

    func testPlaybackRatePanelExcludesCastingModeAndShowsCastingReason() throws {
        let dir = try makeTempDirectory(prefix: "PlaybackRateCasting")
        let player = makeIsolatedPlayer(directory: dir)
        player.currentSong = makeSong(id: "track-1")
        player.playbackSettings.outputMode = .effects

        XCTAssertEqual(MacPlaybackRatePanel.availability(player), .available)
        XCTAssertTrue(MacPlaybackRatePanel.canChangeRate(player))
        XCTAssertNil(MacPlaybackRatePanel.shortUnavailableReason(for: player))

        // High-fidelity music mode -> disabled with high-fidelity reason
        player.playbackSettings.outputMode = .highFidelity
        XCTAssertEqual(MacPlaybackRatePanel.availability(player), .highFidelity)
        XCTAssertFalse(MacPlaybackRatePanel.canChangeRate(player))
        XCTAssertEqual(
            MacPlaybackRatePanel.shortUnavailableReason(for: player),
            String(localized: "eq_menu_high_fidelity_unavailable")
        )

        // Casting mode (even for spoken word or effects output!) -> disabled with casting reason
        player.playbackSettings.outputMode = .effects
        player.currentItemIsSpokenWord = true
        player.castingRenderer = RemoteRenderer(
            udn: "dlna-test",
            friendlyName: "Living Room Speaker",
            host: "192.168.1.50",
            location: URL(string: "http://192.168.1.50:1400/description.xml")!,
            avTransportControlURL: URL(string: "http://192.168.1.50:1400/MediaRenderer/AVTransport/Control")!,
            lastSeen: Date()
        )
        defer { player.castingRenderer = nil }

        XCTAssertTrue(player.isCastingMode)
        XCTAssertEqual(MacPlaybackRatePanel.availability(player), .casting)
        XCTAssertFalse(MacPlaybackRatePanel.canChangeRate(player))
        XCTAssertEqual(MacPlaybackRatePanel.currentRate(player), 1.0)
        XCTAssertEqual(
            MacPlaybackRatePanel.shortUnavailableReason(for: player),
            String(localized: "playback_pitch_casting_unavailable")
        )
        XCTAssertEqual(
            MacPlaybackRatePanel.detailUnavailableMessage(for: player),
            String(localized: "playback_pitch_casting_unavailable")
        )
    }
}
