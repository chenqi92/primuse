#if os(iOS)
import Observation
import os
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class NowPlayingMenuItemsEditorTests: XCTestCase {
    private var testLibrary: MusicLibrary?
    private var tempDirectory: URL?

    override func tearDown() async throws {
        await testLibrary?.waitForCatalogMirror()
        await testLibrary?.stopCatalogMirror()
        testLibrary?.catalogHost?.mirror.caughtUpCatalog?.close()
        testLibrary = nil
        if let tempDirectory {
            await withCheckedContinuation { finished in
                SourceCacheReclamationQueue.enqueue { finished.resume() }
            }
            try? FileManager.default.removeItem(at: tempDirectory)
            self.tempDirectory = nil
        }
    }

    func testEveryMenuItemHasAnEditorSwitchAndSavedTransitionIsConfigurable() {
        let musicItems = NowPlayingMenuItemsEditor.groups.flatMap(\.1)
        let audiobookItems = SpokenWordMenuItemsEditor.audiobookGroups.flatMap(\.1)
        let podcastItems = SpokenWordMenuItemsEditor.podcastGroups.flatMap(\.1)

        XCTAssertTrue(musicItems.contains(.savedTransition))
        XCTAssertEqual(Set(musicItems).count, musicItems.count)
        XCTAssertEqual(
            Set(musicItems + audiobookItems + podcastItems),
            Set(NowPlayingMenuItem.allCases)
        )

        XCTAssertTrue(NowPlayingMenuItem.savedTransition.isOfferedInEditor)
        XCTAssertEqual(NowPlayingMenuItem.savedTransition.editorSymbol, SavedTransitionEditor.symbol)
        XCTAssertEqual(NowPlayingMenuItem.savedTransition.editorTitleKey, LocalizedStringKey("saved_transition_menu"))
        XCTAssertEqual(NowPlayingMenuItem.like.editorTitleKey, LocalizedStringKey("player_controls_action_like"))
        XCTAssertEqual(NowPlayingMenuItem.exportText.editorTitleKey, LocalizedStringKey("lyrics_export_menu"))
        for key in ["saved_transition_menu", "player_menu_unlike", "player_controls_action_like", "a11y_like", "a11y_unlike"] {
            let value = String(localized: String.LocalizationValue(key))
            XCTAssertNotEqual(value, key)
            XCTAssertFalse(value.isEmpty)
        }
    }

    func testMixWithOthersUsesPlaybackSettingTitleAndOnlyAppearsInMusicPlaybackGroup() throws {
        let item = NowPlayingMenuItem.mixWithOthers
        let setting = try XCTUnwrap(SettingsCatalog.byID["playback.mixWithOthers"])
        XCTAssertEqual(item.editorTitleKey, LocalizedStringKey(setting.titleKey))
        XCTAssertTrue(item.isOfferedInEditor)
        let groups = NowPlayingMenuItemsEditor.groups.filter { $0.1.contains(item) }
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.0, NowPlayingMenuGroup.playback.titleKey)
        XCTAssertFalse(SpokenWordMenuItemsEditor.audiobookGroups.flatMap(\.1).contains(item))
        XCTAssertFalse(SpokenWordMenuItemsEditor.podcastGroups.flatMap(\.1).contains(item))
        let hidden = NowPlayingControlLayout.default.settingMenuItem(item, visible: false)
        XCTAssertTrue(hidden.showsMenuItem(.audioEffects))
        XCTAssertTrue(hidden.showingAllMenuItems().showsMenuItem(item))
    }

    func testShowInLibraryIgnoresTagUpdatesButTracksMembershipAndVisibility() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MenuLibrary-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectory = directory
        let library = MusicLibrary(storageDirectory: directory)
        testLibrary = library
        let song = Song(id: "now", title: "Now", fileFormat: .flac, filePath: "/now.flac", sourceID: "music")
        library.addSongs([song])
        let revisions = try XCTUnwrap(library.catalogHost?.revisions)
        func target() -> String? {
            ShowCurrentSongInLibraryButton.visibleSongID(for: song, library: library)
        }

        let changed = OSAllocatedUnfairLock(initialState: false)
        func observeTarget() -> String? {
            changed.withLock { $0 = false }
            return withObservationTracking {
                target()
            } onChange: {
                changed.withLock { $0 = true }
            }
        }
        XCTAssertEqual(observeTarget(), song.id)
        revisions.apply(LibraryCatalogChange(
            insertedRowids: [], updatedRowids: [1], deletedRowids: [], touchedSourceIDs: [song.sourceID],
            invalidatesEverything: false, catalogRevision: revisions.catalogRevision + 1
        ))
        XCTAssertFalse(changed.withLock { $0 }, "A metadata-only write must not invalidate an open menu action")
        revisions.apply(LibraryCatalogChange(
            insertedRowids: [2], updatedRowids: [], deletedRowids: [], touchedSourceIDs: [song.sourceID],
            invalidatesEverything: false, catalogRevision: revisions.catalogRevision + 1
        ))
        XCTAssertTrue(changed.withLock { $0 })
        XCTAssertEqual(observeTarget(), song.id)
        library.updateDisabledSourceIDs([song.sourceID])
        XCTAssertTrue(changed.withLock { $0 })
        XCTAssertNil(target())
        library.updateDisabledSourceIDs([])
        XCTAssertEqual(target(), song.id)
        _ = library.deleteSong(song)
        XCTAssertNil(target())
    }

    func testMusicHapticsVisibilityPersistsIndependentlyOfOtherPlaybackActions() {
        XCTAssertTrue(NowPlayingMenuGroup.playback.defaultItems.contains(.musicHaptics))
        XCTAssertFalse(SpokenWordMenuItemsEditor.audiobookGroups.flatMap(\.1).contains(.musicHaptics))
        XCTAssertFalse(SpokenWordMenuItemsEditor.podcastGroups.flatMap(\.1).contains(.musicHaptics))
        let hidden = NowPlayingControlLayout.default.settingMenuItem(.musicHaptics, visible: false)
        let restored = NowPlayingControlLayout.decode(hidden.encoded())
        XCTAssertFalse(restored.showsMenuItem(.musicHaptics))
        XCTAssertTrue(restored.showsMenuItem(.equalizer))
        XCTAssertTrue(restored.settingMenuItem(.musicHaptics, visible: true).showsMenuItem(.musicHaptics))
    }

    func testDuoTitleGroupOnlyReservesSpaceForVisibleButtonTargets() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TitleGroup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectory = directory
        let player = AudioPlayerService(
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
        defer { player.currentSong = nil }
        let appearance = NowPlayingAppearance(colorScheme: .light, contrast: .standard)
        let context = NowPlayingPreviewContext(
            canvas: .current(verticalBar: .trailing), selectedSlot: nil, slotMode: .plain,
            strokeScale: 1, animatesStage: false, onSelect: { _ in }
        )
        func previewSize(_ controls: NowPlayingToolColumnTitleControls, lyrics: Bool = false) -> CGSize {
            let preview = PreviewTitleToolGroup(
                context: context, appearance: appearance, layout: .default,
                lyrics: lyrics ? .default : nil, titleStorage: controls.encoded()
            )
            let host = UIHostingController(rootView: preview.environment(player).fixedSize())
            return host.sizeThatFits(in: CGSize(width: 400, height: 80))
        }

        var song = Song(id: "title", title: "Lantern", duration: 180, fileFormat: .flac,
                        filePath: "lantern.flac", sourceID: "test")
        player.currentSong = song
        let single = NowPlayingToolColumnTitleControls.default.placing(.action(.like), in: .primary)
        let pair = single.placing(.action(.queue), in: .secondary)
        XCTAssertEqual(previewSize(.default), .zero)
        XCTAssertEqual(previewSize(single), CGSize(width: 44, height: 44))
        XCTAssertEqual(previewSize(pair), CGSize(width: 88, height: 44))
        XCTAssertEqual(previewSize(pair, lyrics: true), CGSize(width: 132, height: 44))
        XCTAssertEqual(previewSize(pair.placing(.action(.karaoke), in: .primary), lyrics: true), CGSize(width: 88, height: 44))

        song.mvPath = "lantern.mp4"
        player.currentSong = song
        XCTAssertEqual(previewSize(.default), CGSize(width: 44, height: 44))
        XCTAssertEqual(previewSize(pair, lyrics: true), CGSize(width: 176, height: 44))
        song.mvPath = song.filePath
        player.currentSong = song
        XCTAssertEqual(previewSize(.default), .zero)
    }

    func testQueueToolbarUsesBorderlessMoreIconAndShufflePreferenceActivatesShuffle() throws {
        XCTAssertEqual(QueueView.moreToolbarSymbolName, "ellipsis")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QueueToolbar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectory = directory

        let suite = "QueueToolbar-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.lockScreenLyricsEnabled = false
        let player = AudioPlayerService(
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )

        let one = Song(id: "q-1", title: "One", artistName: "Artist", duration: 180, fileFormat: .flac, filePath: "", sourceID: "s")
        let two = Song(id: "q-2", title: "Two", artistName: "Artist", duration: 180, fileFormat: .flac, filePath: "", sourceID: "s")

        player.queueEntries = [QueueEntry(song: one)]
        player.currentSong = one
        QueueView.selectShufflePreference(.rareSongs, on: player)
        XCTAssertEqual(player.playbackSettings.shufflePreference, .rareSongs)
        XCTAssertFalse(player.shuffleEnabled)

        player.queueEntries = [one, two].map { QueueEntry(song: $0) }
        QueueView.selectShufflePreference(.frequentSongs, on: player)
        XCTAssertEqual(player.playbackSettings.shufflePreference, .frequentSongs)
        XCTAssertTrue(player.shuffleEnabled)
        XCTAssertEqual(player.repeatMode, .off)

        player.applyPlaybackOrderMode(.repeatAll)
        XCTAssertFalse(player.shuffleEnabled)
        XCTAssertEqual(player.repeatMode, .all)
        QueueView.selectShufflePreference(.rareArtists, on: player)
        XCTAssertEqual(player.playbackSettings.shufflePreference, .rareArtists)
        XCTAssertTrue(player.shuffleEnabled)
        XCTAssertEqual(player.repeatMode, .all)

        player.applyPlaybackOrderMode(.repeatOne)
        XCTAssertEqual(player.repeatMode, .one)
        QueueView.selectShufflePreference(.uniform, on: player)
        XCTAssertEqual(player.playbackSettings.shufflePreference, .uniform)
        XCTAssertTrue(player.shuffleEnabled)
        XCTAssertEqual(player.repeatMode, .all)

        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("Library"))
        testLibrary = library
        let host = UIHostingController(
            rootView: QueueView(player: player)
                .environment(library)
                .environment(SourceManager(sourcesProvider: { [] }))
        )
        host.loadViewIfNeeded()
        host.view.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        host.view.layoutIfNeeded()
    }
}
#endif
