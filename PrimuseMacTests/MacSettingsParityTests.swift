#if os(macOS)
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class MacSettingsParityTests: XCTestCase {
    // MARK: - SET-P1-1 & SET-P1-2: Transcription sheet & search deep-link navigation

    func testSelectingTranscriptionItemsPresentsSheetWithFocusedSettingID() throws {
        let navigation = MacSettingsNavigationModel()
        let transcriptionItem = try XCTUnwrap(SettingsCatalog.byID["lyrics.transcriptionAPIKey"])

        navigation.select(item: transcriptionItem)

        XCTAssertEqual(navigation.tab, .lyrics)
        XCTAssertEqual(navigation.settingID, "lyrics.transcription")
        XCTAssertTrue(navigation.showsTranscriptionSheet)
        XCTAssertEqual(navigation.transcriptionSettingID, "lyrics.transcriptionAPIKey")
        XCTAssertFalse(navigation.showsCacheSync)

        let serviceItem = try XCTUnwrap(SettingsCatalog.byID["lyrics.transcriptionService"])
        navigation.select(item: serviceItem)
        XCTAssertTrue(navigation.showsTranscriptionSheet)
        XCTAssertEqual(navigation.transcriptionSettingID, "lyrics.transcriptionService")

        navigation.select(tab: .playback)
        XCTAssertEqual(navigation.tab, .playback)
        XCTAssertFalse(navigation.showsTranscriptionSheet)
        XCTAssertNil(navigation.transcriptionSettingID)
    }

    func testSelectingCacheSyncItemsPreservesFocusedSettingIDInsteadOfDroppingIt() throws {
        let navigation = MacSettingsNavigationModel()
        let cacheSyncIDs = [
            "cacheSync.inventory",
            "cacheSync.refreshPeers",
            "cacheSync.compare",
            "cacheSync.testThree",
            "cacheSync.syncAll",
            "cacheSync.stop",
            "cacheSync.retry",
        ]

        for id in cacheSyncIDs {
            let item = try XCTUnwrap(SettingsCatalog.byID[id], "Missing catalog item \(id)")
            XCTAssertEqual(item.macPage, .cacheSync)
            XCTAssertEqual(item.anchorID, id)

            navigation.select(item: item)
            XCTAssertTrue(navigation.showsCacheSync)
            XCTAssertEqual(navigation.cacheSyncSettingID, id)
            XCTAssertNil(navigation.settingID)
        }

        let pageItem = try XCTUnwrap(SettingsCatalog.byID["page.cacheSync"])
        navigation.select(item: pageItem)
        XCTAssertTrue(navigation.showsCacheSync)
        XCTAssertNil(navigation.cacheSyncSettingID)
    }

    func testKeyboardClearShortcutAndAboutRepositoryResolveToRealMacAnchors() throws {
        let clearShortcut = try XCTUnwrap(SettingsCatalog.byID["keyboard.clearShortcut"])
        XCTAssertEqual(clearShortcut.macPage, .keyboard)
        XCTAssertNotEqual(clearShortcut.anchorID, "page.keyboard")
        XCTAssertEqual(clearShortcut.anchorID, "keyboard.playPause")

        let repository = try XCTUnwrap(SettingsCatalog.byID["about.repository"])
        XCTAssertEqual(repository.macPage, .about)
        XCTAssertEqual(repository.anchorID, "about.licenses")
    }

    func testSelectingDiagnosticItemsFocusesAboutAndOpensDiagnosticsWindow() throws {
        let navigation = MacSettingsNavigationModel()
        var openedCount = 0
        navigation.onOpenDiagnostics = { openedCount += 1 }

        for id in [
            "diagnostics.shareReport",
            "diagnostics.sendReports",
            "diagnostics.clearReports",
            "diagnostics.detailedLogging",
        ] {
            let item = try XCTUnwrap(SettingsCatalog.byID[id], "Missing diagnostic catalog item \(id)")
            XCTAssertEqual(item.macPage, .about)
            XCTAssertEqual(item.anchorID, "about.diagnostics")

            navigation.select(item: item)
            XCTAssertEqual(navigation.tab, .about)
            XCTAssertEqual(navigation.settingID, id)
        }
        XCTAssertEqual(openedCount, 4)
    }

    // MARK: - SET-P1-3: Non-functional Room Size removed

    func testNoOpReverbRoomSizeRemovedFromCatalog() {
        XCTAssertNil(SettingsCatalog.byID["effects.reverbRoomSize"])
        XCTAssertFalse(SettingsCatalog.definitions.contains { $0.id == "effects.reverbRoomSize" })
    }

    // MARK: - SET-P1-4: Cancel pending Last.fm authorization

    func testClearingPendingLastFmAuthTokenUnblocksPendingAuthorization() {
        let previous = LastFmCredentialsStore.loadPendingAuthToken()
        defer { LastFmCredentialsStore.savePendingAuthToken(previous) }

        LastFmCredentialsStore.savePendingAuthToken("wave3-pending-token")
        XCTAssertEqual(LastFmCredentialsStore.loadPendingAuthToken(), "wave3-pending-token")

        ScrobbleSettingsView.clearPendingLastFmAuthToken()
        XCTAssertNil(LastFmCredentialsStore.loadPendingAuthToken())
    }

    // MARK: - SET-P1-5: Widgets publisher, catalog, clickable toggle & no personal hostname

    func testSourcesSnapshotPublishesOnReenableAndClearsWhenDisabled() {
        let sources = [
            MusicSource(id: "src-1", name: "Local Library", type: .local, isEnabled: true, songCount: 120),
            MusicSource(id: "src-2", name: "Navidrome", type: .navidrome, isEnabled: false, songCount: 30),
        ]

        var published: SourcesSnapshot?
        var clearCount = 0

        MacWidgetDataPublisher.syncSourcesSnapshot(
            syncEnabled: true,
            sourcesWidgetEnabled: true,
            sources: sources,
            publish: { published = $0 },
            clear: { clearCount += 1 }
        )
        XCTAssertEqual(clearCount, 0)
        XCTAssertEqual(published?.totalIndexed, 150)
        XCTAssertEqual(published?.sources.count, 2)
        XCTAssertEqual(published?.sources.first?.status, .online)
        XCTAssertEqual(published?.sources.last?.status, .disabled)

        published = nil
        MacWidgetDataPublisher.syncSourcesSnapshot(
            syncEnabled: true,
            sourcesWidgetEnabled: false,
            sources: sources,
            publish: { published = $0 },
            clear: { clearCount += 1 }
        )
        XCTAssertNil(published)
        XCTAssertEqual(clearCount, 1)

        MacWidgetDataPublisher.syncSourcesSnapshot(
            syncEnabled: false,
            sourcesWidgetEnabled: true,
            sources: sources,
            publish: { published = $0 },
            clear: { clearCount += 1 }
        )
        XCTAssertNil(published)
        XCTAssertEqual(clearCount, 2)
    }

    func testShippedWidgetCatalogCoversAdditionalWidgetsAndExcludesPersonalHostname() {
        let ids = Set(MacShippedWidgetCatalog.additionalShippedEntries.map(\.id))
        XCTAssertEqual(ids, [
            "NowPlayingClassicWidget",
            "SpokenWordShelfWidget",
            "PodcastWidget",
            "RecentPodcastWidget",
            "RadioWidget",
            "ListeningDeskWidget",
        ])
        for entry in MacShippedWidgetCatalog.additionalShippedEntries {
            XCTAssertFalse(entry.title.localizedCaseInsensitiveContains("cqnas"))
            XCTAssertFalse(entry.sizesText.isEmpty)
        }
    }

    func testWidgetPlaybackIntentsRespectClickableInteractionSetting() async throws {
        guard let defaults = UserDefaults(suiteName: PrimuseConstants.appGroupIdentifier) else {
            throw XCTSkip("App Group defaults unavailable in this test environment")
        }
        let previousValue = defaults.object(forKey: PrimuseConstants.widgetClickableInteractionKey)
        let bridge = PrimuseIntentBridge.shared
        let prevHasLoaded = bridge.hasLoadedPlayback
        let prevRestore = bridge.restorePlaybackSession
        let prevSetPlaying = bridge.setPlaying
        let prevNext = bridge.next
        let prevPrevious = bridge.previous
        let prevSkipBack = bridge.skipBackward
        let prevSkipForward = bridge.skipForward
        let prevShuffle = bridge.shuffleLibrary
        let prevRepeat = bridge.setRepeatMode
        let prevLiked = bridge.setLiked
        let prevToggleBook = bridge.togglePlaybackIfCurrentBook
        let prevResumeBook = bridge.resumeSpokenWordBook
        let prevStopRadio = bridge.stopRadioStationIfPlaying
        let prevPlayRadio = bridge.playRadioStation
        let prevToggleItem = bridge.togglePlaybackIfCurrentItem
        let prevPlayPodcast = bridge.playPodcastEpisode
        let prevPlayRecentAlbum = bridge.playRecentAlbum

        defer {
            if let previousValue {
                defaults.set(previousValue, forKey: PrimuseConstants.widgetClickableInteractionKey)
            } else {
                defaults.removeObject(forKey: PrimuseConstants.widgetClickableInteractionKey)
            }
            bridge.hasLoadedPlayback = prevHasLoaded
            bridge.restorePlaybackSession = prevRestore
            bridge.setPlaying = prevSetPlaying
            bridge.next = prevNext
            bridge.previous = prevPrevious
            bridge.skipBackward = prevSkipBack
            bridge.skipForward = prevSkipForward
            bridge.shuffleLibrary = prevShuffle
            bridge.setRepeatMode = prevRepeat
            bridge.setLiked = prevLiked
            bridge.togglePlaybackIfCurrentBook = prevToggleBook
            bridge.resumeSpokenWordBook = prevResumeBook
            bridge.stopRadioStationIfPlaying = prevStopRadio
            bridge.playRadioStation = prevPlayRadio
            bridge.togglePlaybackIfCurrentItem = prevToggleItem
            bridge.playPodcastEpisode = prevPlayPodcast
            bridge.playRecentAlbum = prevPlayRecentAlbum
        }

        // Widget-only intents stay hidden from Shortcuts; shared intents remain discoverable.
        XCTAssertFalse(PrimuseWidgetSetPlayingIntent.isDiscoverable)
        XCTAssertFalse(PrimuseWidgetNextIntent.isDiscoverable)
        XCTAssertFalse(PrimuseWidgetPreviousIntent.isDiscoverable)
        XCTAssertFalse(PrimuseWidgetSetLikedIntent.isDiscoverable)
        XCTAssertFalse(PrimuseWidgetSkipBackwardIntent.isDiscoverable)
        XCTAssertFalse(PrimuseWidgetSkipForwardIntent.isDiscoverable)
        XCTAssertFalse(PrimuseWidgetShuffleAllIntent.isDiscoverable)
        XCTAssertFalse(PrimuseWidgetSetRepeatModeIntent.isDiscoverable)
        XCTAssertFalse(PrimuseResumeSpokenWordBookIntent.isDiscoverable)
        XCTAssertFalse(PrimusePlayListeningWidgetIntent.isDiscoverable)
        XCTAssertFalse(PrimusePlayRecentAlbumIntent.isDiscoverable)

        XCTAssertTrue(PrimuseSetPlayingIntent.isDiscoverable)
        XCTAssertTrue(PrimuseNextIntent.isDiscoverable)
        XCTAssertTrue(PrimusePreviousIntent.isDiscoverable)
        XCTAssertTrue(PrimuseSetLikedIntent.isDiscoverable)
        XCTAssertTrue(PrimuseSkipBackwardIntent.isDiscoverable)
        XCTAssertTrue(PrimuseSkipForwardIntent.isDiscoverable)
        XCTAssertTrue(PrimuseShuffleAllIntent.isDiscoverable)
        XCTAssertTrue(PrimuseSetRepeatModeIntent.isDiscoverable)

        var invocations = 0
        bridge.hasLoadedPlayback = { true }
        bridge.restorePlaybackSession = { true }
        bridge.setPlaying = { _ in invocations += 1 }
        bridge.next = { _ in invocations += 1 }
        bridge.previous = { _ in invocations += 1 }
        bridge.skipBackward = { invocations += 1 }
        bridge.skipForward = { invocations += 1 }
        bridge.shuffleLibrary = { invocations += 1 }
        bridge.setRepeatMode = { _ in invocations += 1 }
        bridge.setLiked = { _ in invocations += 1 }
        bridge.togglePlaybackIfCurrentBook = { _ in invocations += 1; return true }
        bridge.resumeSpokenWordBook = { _ in invocations += 1; return true }
        bridge.stopRadioStationIfPlaying = { _ in invocations += 1; return true }
        bridge.playRadioStation = { _ in invocations += 1; return .playing(name: "Jazz") }
        bridge.togglePlaybackIfCurrentItem = { _ in invocations += 1; return true }
        bridge.playPodcastEpisode = { _ in invocations += 1; return true }
        bridge.playRecentAlbum = { _ in invocations += 1; return true }

        // When Clickable Interaction is OFF, widget-specific intents must be no-ops.
        defaults.set(false, forKey: PrimuseConstants.widgetClickableInteractionKey)
        XCTAssertFalse(WidgetSettings.clickableInteractionEnabled())

        _ = try await PrimuseWidgetSetPlayingIntent(value: true).perform()
        _ = try await PrimuseWidgetNextIntent().perform()
        _ = try await PrimuseWidgetPreviousIntent().perform()
        _ = try await PrimuseWidgetSetLikedIntent(value: true).perform()
        _ = try await PrimuseWidgetSkipBackwardIntent().perform()
        _ = try await PrimuseWidgetSkipForwardIntent().perform()
        _ = try await PrimuseWidgetShuffleAllIntent().perform()
        _ = try await PrimuseWidgetSetRepeatModeIntent(mode: .all).perform()
        _ = try await PrimuseResumeSpokenWordBookIntent(bookID: "book-1").perform()
        _ = try await PrimusePlayListeningWidgetIntent(itemID: "radio-1", kind: ListeningWidgetKind.radio.rawValue).perform()
        _ = try await PrimusePlayListeningWidgetIntent(itemID: "ep-1", kind: ListeningWidgetKind.podcast.rawValue).perform()
        _ = try await PrimusePlayRecentAlbumIntent(albumKey: "album-1").perform()
        XCTAssertEqual(invocations, 0)

        // Shared Control Center & Shortcuts intents MUST keep working even when widget clicks are OFF.
        _ = try await PrimuseSetPlayingIntent(value: true).perform()
        _ = try await PrimuseNextIntent().perform()
        _ = try await PrimusePreviousIntent().perform()
        _ = try await PrimuseSetLikedIntent(value: true).perform()
        _ = try await PrimuseSkipBackwardIntent().perform()
        _ = try await PrimuseSkipForwardIntent().perform()
        _ = try await PrimuseShuffleAllIntent().perform()
        _ = try await PrimuseSetRepeatModeIntent(mode: .one).perform()
        XCTAssertEqual(invocations, 8)

        // When Clickable Interaction is ON, every widget-specific intent invokes the bridge.
        invocations = 0
        defaults.set(true, forKey: PrimuseConstants.widgetClickableInteractionKey)
        XCTAssertTrue(WidgetSettings.clickableInteractionEnabled())

        _ = try await PrimuseWidgetSetPlayingIntent(value: true).perform()
        _ = try await PrimuseWidgetNextIntent().perform()
        _ = try await PrimuseWidgetPreviousIntent().perform()
        _ = try await PrimuseWidgetSetLikedIntent(value: true).perform()
        _ = try await PrimuseWidgetSkipBackwardIntent().perform()
        _ = try await PrimuseWidgetSkipForwardIntent().perform()
        _ = try await PrimuseWidgetShuffleAllIntent().perform()
        _ = try await PrimuseWidgetSetRepeatModeIntent(mode: .all).perform()
        _ = try await PrimuseResumeSpokenWordBookIntent(bookID: "book-1").perform()
        _ = try await PrimusePlayListeningWidgetIntent(itemID: "radio-1", kind: ListeningWidgetKind.radio.rawValue).perform()
        _ = try await PrimusePlayListeningWidgetIntent(itemID: "ep-1", kind: ListeningWidgetKind.podcast.rawValue).perform()
        _ = try await PrimusePlayRecentAlbumIntent(albumKey: "album-1").perform()
        XCTAssertEqual(invocations, 12)
    }

    // MARK: - SET-P1-6: Diagnostics Export Logs gating

    func testDiagnosticsExportLogsButtonFollowsDistributionChannelPolicy() {
        XCTAssertFalse(MacDiagnosticsWindowView.exposesExportLogsButton(channel: .appStore))
        XCTAssertTrue(MacDiagnosticsWindowView.exposesExportLogsButton(channel: .testFlight))
        XCTAssertTrue(MacDiagnosticsWindowView.exposesExportLogsButton(channel: .development))
    }

    // MARK: - SET-P1-7, SET-P2-1 & SET-P2-2: Parity catalog entries, toggles & preconditions

    func testMacSettingsCatalogRegistersAllParityAndPreviouslyOrphanEntries() throws {
        let all = SettingsCatalog.definitions
        XCTAssertEqual(Set(all.map(\.id)).count, all.count)
        XCTAssertTrue(SettingsCatalog.available.allSatisfy { $0.page?.available == true })

        let expectedMacEntries: [(id: String, page: SettingsPage, anchor: String)] = [
            ("playback.headTracking", .playback, "playback.headTracking"),
            ("playback.replayGainPreamp", .playback, "playback.replayGainPreamp"),
            ("playback.medleyPrefersPlaybackRange", .playback, "playback.medleyPrefersPlaybackRange"),
            ("playback.medleyDataPrompt", .playback, "playback.medleyDataPrompt"),
            ("playback.dislikedSongs", .playback, "playback.dislikedSongs"),
            ("playback.dislikedPlaylistShowInList", .playback, "playback.dislikedPlaylistShowInList"),
            ("appearance.playbackBarPosition", .appearance, "appearance.playbackBarPosition"),
            ("appearance.customAmbientColor", .appearance, "appearance.customAmbientColor"),
            ("library.detailBackdropCustomColor", .appearance, "library.detailBackdropCustomColor"),
            ("library.marksComments", .appearance, "library.marksComments"),
            ("home.freeformMode", .appearance, "home.freeformMode"),
            ("home.macOverview", .appearance, "home.macOverview"),
            ("home.macPipeline", .appearance, "home.macPipeline"),
            ("home.audiobooks", .appearance, "home.macBooks"),
            ("lyrics.blurInactive", .lyrics, "lyrics.blurInactive"),
            ("appearance.lyricsMotion", .lyrics, "appearance.lyricsMotion"),
            ("lyrics.islandAlwaysOnTop", .lyrics, "lyrics.islandAlwaysOnTop"),
            ("lyrics.islandCompactMenuBar", .lyrics, "lyrics.islandCompactMenuBar"),
            ("lyrics.interludeAlways", .lyrics, "lyrics.interludeAlways"),
            ("lyrics.wordAlignmentModel", .lyrics, "lyrics.wordAlignmentModel"),
            ("lyrics.transcriptionService", .transcription, "lyrics.transcriptionService"),
            ("storage.offlineCompactExisting", .storage, "storage.offlineCompactExisting"),
            ("storage.yearlyArtwork", .storage, "storage.yearlyArtwork"),
            ("scraping.pendingWriteback", .scraping, "scraping.pendingWriteback"),
            ("intelligence.listeningIntentAI", .intelligence, "intelligence.listeningIntentAI"),
            ("deleted.localRemovals", .deleted, "deleted.localRemovals"),
            ("keyboard.globalHotKeysClearAll", .keyboard, "keyboard.globalHotKeys"),
        ]

        for entry in expectedMacEntries {
            let def = try XCTUnwrap(SettingsCatalog.byID[entry.id], "Missing macOS catalog entry \(entry.id)")
            XCTAssertEqual(def.page, entry.page, entry.id)
            XCTAssertEqual(def.anchorID, entry.anchor, entry.id)
            XCTAssertFalse(def.title.isEmpty, entry.id)
            XCTAssertNotEqual(def.title, def.titleKey, "Title key not localized for \(entry.id)")
        }

        // DLNA remains iOS-only and must not appear in macOS catalog.
        XCTAssertNil(SettingsCatalog.byID["dlna.enabled"])
    }

    func testSettingsActionServiceTogglesNewMacParityItemsAndReportsPreconditions() throws {
        let suite = "MacSettingsParityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let playback = PlaybackSettingsStore(defaults: defaults)
        playback.outputMode = .effects
        let service = SettingsActionService(playback: playback, defaults: defaults)

        // Spatial head tracking requires spatialAudioEnabled first.
        playback.spatialAudioEnabled = false
        XCTAssertNotNil(service.unavailableReason(for: "playback.headTracking"))
        try service.setEnabled(true, for: "playback.spatialAudio")
        XCTAssertNil(service.unavailableReason(for: "playback.headTracking"))
        try service.setEnabled(true, for: "playback.headTracking")
        XCTAssertTrue(playback.spatialHeadTrackingEnabled)

        // Lyrics island toggles & immersive lyrics motion & blur inactive lyrics.
        for id in [
            "lyrics.islandAlwaysOnTop",
            "lyrics.islandCompactMenuBar",
            "appearance.lyricsMotion",
            "lyrics.blurInactive",
        ] {
            XCTAssertTrue(SettingsActionService.toggleIDs.contains(id), id)
            try service.setEnabled(true, for: id)
            XCTAssertEqual(service.booleanValue(for: id), true, id)
            try service.setEnabled(false, for: id)
            XCTAssertEqual(service.booleanValue(for: id), false, id)
        }

        // Prewarm queue precondition when audio cache is disabled.
        playback.audioCacheEnabled = false
        XCTAssertNotNil(service.unavailableReason(for: "playback.prewarmQueue"))
        playback.audioCacheEnabled = true
        XCTAssertNil(service.unavailableReason(for: "playback.prewarmQueue"))

        // ReplayGain preamp precondition when ReplayGain is disabled.
        playback.replayGainEnabled = false
        XCTAssertNotNil(service.unavailableReason(for: "playback.replayGainPreamp"))
        playback.replayGainEnabled = true
        XCTAssertNil(service.unavailableReason(for: "playback.replayGainPreamp"))

        // Classic home section precondition when freeform home layout is active.
        XCTAssertNil(service.unavailableReason(for: "home.albumPick"))
        let scheme = HomeFreeformScheme(id: "custom-1", name: "Custom")
        let workspace = HomeFreeformWorkspace(activeMode: .freeform(schemeID: scheme.id), schemes: [scheme])
        defaults.set(workspace.encoded(), forKey: HomeFreeformWorkspace.storageKey)
        XCTAssertNotNil(service.unavailableReason(for: "home.albumPick"))
        XCTAssertNotNil(service.unavailableReason(for: "home.order"))
        XCTAssertNotNil(service.unavailableReason(for: "home.radio"))
        XCTAssertNil(service.unavailableReason(for: "home.freeformMode"))
    }

    // MARK: - SET-P1-8: Onboarding source persistence & initial scan policy

    func testOnboardingScansWholeLibrarySourcesAndLeavesTheOthersToTheirFolderChoice() {
        let localSource = MusicSource(name: "Music Folder", type: .local, basePath: "/tmp/music")
        let jellyfin = MusicSource(name: "Jellyfin", type: .jellyfin, host: "jf.local")
        let emby = MusicSource(name: "Emby", type: .emby, host: "emby.local")
        let navidrome = MusicSource(name: "Navidrome", type: .navidrome, host: "nd.local")
        let smb = MusicSource(name: "SMB Share", type: .smb, host: "nas.local")
        let webdav = MusicSource(name: "WebDAV", type: .webdav, host: "dav.local")
        let plex = MusicSource(name: "Plex", type: .plex, host: "plex.local")
        let synology = MusicSource(name: "Synology", type: .synology, host: "dsm.local")
        let appleMusic = MusicSource(name: "Apple Music", type: .appleMusic)
        let baiduPan = MusicSource(name: "Baidu", type: .baiduPan)

        // Durable persistence covers preflight media servers (Jellyfin/Emby) and local sources.
        XCTAssertTrue(OnboardingSourceCreationPolicy.requiresDurablePersistence(for: jellyfin))
        XCTAssertTrue(OnboardingSourceCreationPolicy.requiresDurablePersistence(for: emby))
        XCTAssertTrue(OnboardingSourceCreationPolicy.requiresDurablePersistence(for: localSource))
        XCTAssertFalse(OnboardingSourceCreationPolicy.requiresDurablePersistence(for: smb))
        XCTAssertFalse(OnboardingSourceCreationPolicy.requiresDurablePersistence(for: navidrome))

        // Local folders and media servers cover their whole source, so they scan right after saving.
        for source in [localSource, jellyfin, emby, navidrome, plex] {
            XCTAssertTrue(
                OnboardingSourceCreationPolicy.shouldScanImmediatelyAfterAdd(for: source),
                "Expected immediate scan for \(source.type.rawValue)"
            )
        }
        // File servers and cloud drives scan once folders are picked; Apple Music has its own sync.
        for source in [smb, webdav, synology, baiduPan, appleMusic] {
            XCTAssertFalse(
                OnboardingSourceCreationPolicy.shouldScanImmediatelyAfterAdd(for: source),
                "Unexpected scan without folders for \(source.type.rawValue)"
            )
        }
    }
}
#endif
