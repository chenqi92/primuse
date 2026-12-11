#if os(iOS)
import CarPlay
import MediaPlayer
import PrimuseKit
import SwiftUI
import XCTest
import Observation
import Synchronization
@testable import Primuse

@MainActor
final class CarPlayEditorRenderingTests: XCTestCase {
    func testTitleLyricsPublishEachLineAndPreserveTrackIdentity() async throws {
        let defaultsName = "CarPlayTitleLyricsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let phone = PlaybackSettingsStore(defaults: defaults)
        phone.lockScreenLyricsEnabled = false
        let settings = CarPlaySettingsStore.shared
        let original = settings.configuration
        let player = AudioPlayerService(playbackSettings: phone, activateAudioSession: { _ in })
        let song = Song(id: UUID().uuidString, title: "纸船夜航", artistName: "窗边乐队",
                        fileFormat: .flac, filePath: "fixture.flac", sourceID: AppleMusicLibraryIdentity.sourceID)
        let lines = ["纸船经过蓝色的桥", "晚风收起远处的帆", "一盏灯在河岸等候", "我们沿着星光回家"]
        let cached = await MetadataAssetStore.shared.cacheLyrics(
            lines.enumerated().map {
                LyricLine(timestamp: Double($0.offset) * 0.5, text: $0.element, isSynchronized: true)
            }, forSongID: song.id, force: true)
        XCTAssertTrue(cached)
        addTeardownBlock { @MainActor in
            player.currentSong = nil
            player.clearNowPlayingInfo()
            settings.configuration = original
            NotificationCenter.default.post(name: .primuseCarPlaySceneDidDisconnect, object: nil)
            _ = await MetadataAssetStore.shared.invalidateLyricsCache(forSongID: song.id)
            defaults.removePersistentDomain(forName: defaultsName)
        }
        settings.configuration.lyricsPosition = .title
        player.currentSong = song
        NotificationCenter.default.post(name: .primuseCarPlaySceneDidConnect, object: nil)
        for _ in 0..<100 {
            if player.lockScreenLyricsPresentation().title == lines[0] { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(player.lockScreenLyricsPresentation().title, lines[0])
        let center = MPNowPlayingInfoCenter.default()
        player.duration = 60
        let cover = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        player.updateNowPlayingArtwork(cover)
        let artwork = try XCTUnwrap(center.nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork)

        // Advance faster than the phone's publish window: every visible line must reach MediaPlayer.
        // The car title switches `lead` seconds before each timestamp to absorb the head unit's display delay.
        let lead = player.carTitleLyricsLookahead
        XCTAssertGreaterThanOrEqual(lead, 0)
        XCTAssertLessThanOrEqual(lead, CarPlayLyricsTimingPolicy.displayLead)
        for (index, line) in lines.enumerated() {
            player.currentTime = max(0, Double(index) * 0.5 - lead + 0.01)
            XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, line)
            XCTAssertEqual((center.nowPlayingInfo?[MPMediaItemPropertyArtist] as? String)?.replacingOccurrences(of: CarTitleLyricsPresentationPolicy.lineChangeMarker, with: ""), "纸船夜航 · 窗边乐队")
            XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String, song.id)
            XCTAssertTrue(center.nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork === artwork)
            XCTAssertFalse(player.pendingLockScreenLyricsPublish)
            let publishedAt = player.lastLockScreenLyricsPublishAt
            player.currentTime += 0.05
            XCTAssertEqual(player.lastLockScreenLyricsPublishAt, publishedAt,
                           "Sampling the same line must not republish metadata")
        }
        let persistentID = try XCTUnwrap(center.nowPlayingInfo?[MPMediaItemPropertyPersistentID] as? NSNumber)
        XCTAssertNotEqual(persistentID.uint64Value, 0)
        player.currentTime = 0.5
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, lines[1])
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyPersistentID] as? NSNumber, persistentID)
        player.updateNowPlayingInfo()
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyPersistentID] as? NSNumber, persistentID)

        let lastLineTime = 1.5
        player.isLoading = true
        player.isPlaying = true
        player.currentTime = lastLineTime - lead - 0.05
        try await Task.sleep(for: .milliseconds(100))
        let ready = Date()
        player.isLoading = false
        XCTAssertEqual(player.systemLyricsPlaybackTime(at: ready), player.currentTime, accuracy: 0.001)
        try await Task.sleep(for: .milliseconds(100))
        player.updateNowPlayingArtwork(cover)
        let refreshed = try XCTUnwrap(center.nowPlayingInfo)
        XCTAssertEqual(refreshed[MPMediaItemPropertyTitle] as? String, lines.last)
        let elapsed = try XCTUnwrap(refreshed[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double)
        XCTAssertGreaterThanOrEqual(elapsed + lead, lastLineTime)
        player.isPlaying = false

        NotificationCenter.default.post(name: .primuseCarPlaySceneDidDisconnect, object: nil)
        for _ in 0..<100 {
            if center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String == song.title { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, song.title)
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyPersistentID] as? NSNumber, persistentID)
        var nextSong = song
        nextSong.id = UUID().uuidString
        nextSong.title = "河港的清晨"
        nextSong.duration = 35
        player.currentTime = 48
        player.updateNowPlayingInfo()
        player.currentSong = nextSong
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String, song.id,
                       "The next item must not be published with the outgoing item's timeline")
        player.currentTime = 0
        player.duration = nextSong.duration
        player.updateNowPlayingInfo()
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, nextSong.title)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 0)
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyPlaybackDuration] as? Double, nextSong.duration)
        let nextID = try XCTUnwrap(center.nowPlayingInfo?[MPMediaItemPropertyPersistentID] as? NSNumber)
        XCTAssertNotEqual(nextID, persistentID)
        player.currentSong = song
        player.updateNowPlayingInfo()
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyPersistentID] as? NSNumber, persistentID)
    }

    func testOpeningFilePublishesItsOwnPlaybackClock() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        try OfflineAudioFixture.writeWAV(to: file, seconds: 4, sampleRate: 44_100, channels: 1)
        let player = AudioPlayerService(activateAudioSession: { _ in })
        defer { player.stop() }
        var song = Song(id: UUID().uuidString, title: "河湾旧站", duration: 60, fileFormat: .wav,
                        filePath: file.path, sourceID: "local-test")
        player.currentSong = song
        player.duration = song.duration
        player.currentTime = 48
        player.updateNowPlayingInfo()

        song.id = UUID().uuidString
        song.title = "小渡口"
        song.duration = 4
        await player.play(song: song, from: file, bypassSystemMediaPlayback: true, shouldRecordPlaybackStart: false)
        let info = try XCTUnwrap(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String, song.id)
        XCTAssertEqual(info[MPMediaItemPropertyPlaybackDuration] as? Double, song.duration)
        XCTAssertLessThan(try XCTUnwrap(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double), 1)
    }

    func testLyricsPositionChangesAndDisconnectRestorePhonePreference() async throws {
        let defaultsName = "CarPlayLyricsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let phone = PlaybackSettingsStore(defaults: defaults)
        phone.lockScreenLyricsEnabled = false
        let settings = CarPlaySettingsStore.shared
        let original = settings.configuration
        let player = AudioPlayerService(playbackSettings: phone, activateAudioSession: { _ in })
        let song = Song(id: UUID().uuidString, title: "晨间公路", artistName: "纸船乐队",
                        fileFormat: .flac, filePath: "fixture.flac", sourceID: AppleMusicLibraryIdentity.sourceID)
        let line = "晨光铺满了前方的路"
        let cached = await MetadataAssetStore.shared.cacheLyrics(
            [LyricLine(timestamp: 0, text: line, isSynchronized: true)], forSongID: song.id, force: true)
        XCTAssertTrue(cached)
        addTeardownBlock { @MainActor in
            player.currentSong = nil
            settings.configuration = original
            NotificationCenter.default.post(name: .primuseCarPlaySceneDidDisconnect, object: nil)
            _ = await MetadataAssetStore.shared.invalidateLyricsCache(forSongID: song.id)
            defaults.removePersistentDomain(forName: defaultsName)
        }
        func waitFor(_ title: String, _ artist: String) async throws {
            for _ in 0..<100 {
                let value = player.lockScreenLyricsPresentation()
                if value.title == title, value.artist.replacingOccurrences(of: CarTitleLyricsPresentationPolicy.lineChangeMarker, with: "") == artist { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(player.lockScreenLyricsPresentation().title, title)
            XCTAssertEqual(player.lockScreenLyricsPresentation().artist.replacingOccurrences(of: CarTitleLyricsPresentationPolicy.lineChangeMarker, with: ""), artist)
        }
        settings.configuration.lyricsPosition = .subtitle
        player.currentSong = song
        player.currentTime = 5
        NotificationCenter.default.post(name: .primuseCarPlaySceneDidConnect, object: nil)
        try await waitFor(song.title, line)
        settings.configuration.lyricsPosition = .title
        try await waitFor(line, "晨间公路 · 纸船乐队")
        settings.configuration.lyricsPosition = .off
        try await waitFor(song.title, "纸船乐队")
        settings.configuration.lyricsPosition = .title
        try await waitFor(line, "晨间公路 · 纸船乐队")
        NotificationCenter.default.post(name: .primuseCarPlaySceneDidDisconnect, object: nil)
        try await waitFor(song.title, "纸船乐队")
        phone.lockScreenLyricsEnabled = true
        try await waitFor(line, "晨间公路 · 纸船乐队")
        settings.configuration.lyricsPosition = .off
        NotificationCenter.default.post(name: .primuseCarPlaySceneDidConnect, object: nil)
        try await waitFor(song.title, "纸船乐队")
        NotificationCenter.default.post(name: .primuseCarPlaySceneDidDisconnect, object: nil)
        try await waitFor(line, "晨间公路 · 纸船乐队")
    }

    func testNativeSpecButtonsAndTopTitleRefreshForTrackAndTranscodeChanges() throws {
        let player = AppServices.shared.playerService
        let settings = CarPlaySettingsStore.shared
        let original = settings.configuration
        let originalSong = player.currentSong
        let originalPlan = player.activeTranscodePlan
        let delegate = CarPlaySceneDelegate()
        defer {
            player.currentSong = originalSong
            player.activeTranscodePlan = originalPlan
            settings.configuration = original
            delegate.refreshNowPlayingButtons()
        }
        var song = Song(id: "carplay-spec-fixture", title: "晨间公路", artistName: "纸船乐队",
                        fileFormat: .flac, filePath: "fixture.flac", sourceID: "fixture",
                        bitRate: 2304, sampleRate: 96_000, bitDepth: 24)
        func topTitle(_ style: CarPlayTopRightAudioInfoStyle = .specs) -> String? {
            settings.configuration.topRightAudioInfoStyle = style
            delegate.refreshNowPlayingButtons()
            return CPNowPlayingTemplate.shared.upNextTitle
        }
        func buttonPNG(_ action: CarPlayNowPlayingAction) throws -> Data {
            try XCTUnwrap((delegate.makeNowPlayingButton(action) as? CPNowPlayingImageButton)?.image?.pngData())
        }
        player.currentSong = song
        player.activeTranscodePlan = .original
        settings.configuration.topRightAction = .audioInfo
        XCTAssertEqual(topTitle(.specs), "FLAC · 24/96 · 2304k")
        XCTAssertEqual(topTitle(.badge), "Hi-Res")
        XCTAssertEqual(topTitle(.badgeAndSpecs), "Hi-Res · 24/96")
        let hiResBadgeImage = try buttonPNG(.audioBadge)
        let originalImage = try buttonPNG(.audioBitRate)
        player.activeTranscodePlan = .transcode(bitRateKbps: 192)
        XCTAssertEqual(topTitle(.specs), "MP3 · 192k")
        XCTAssertEqual(topTitle(.badge), "MP3")
        XCTAssertNotEqual(hiResBadgeImage, try buttonPNG(.audioBadge))
        XCTAssertNotEqual(originalImage, try buttonPNG(.audioBitRate))
        let popup = delegate.audioQualityPopupTemplate(for: song, maximumActionCount: 3)
        XCTAssertEqual(popup.userInfo as? CarPlaySceneDelegate.AudioQualityPopupContext, .init(songID: song.id))
        XCTAssertTrue(popup.titleVariants.contains { $0.contains("MP3 · 192kbps") && $0.contains("FLAC · 24bit/96kHz · 2304kbps") })
        XCTAssertEqual(popup.actions.map(\.title), [String(localized: "carplay_ok")])

        let suite = "CarPlayPopupSwitchingTests.\(UUID().uuidString)"
        let popupDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let popupDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: popupDirectory, withIntermediateDirectories: true)
        defer {
            popupDefaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: popupDirectory)
        }
        let popupSources = SourcesStore(storageDirectoryURL: popupDirectory)
        let navidrome = MusicSource(id: "navidrome-popup-test", name: "Navidrome", type: .navidrome,
                                    host: "music.example.com", port: 443, useSsl: true, username: "tester")
        popupSources.add(navidrome)
        let navidromeSong = Song(id: "carplay-popup-navidrome", title: "Lossless Track", duration: 240,
                                 fileFormat: .flac, filePath: "/songs/42.flac", sourceID: navidrome.id,
                                 bitRate: 1_411, sampleRate: 44_100, bitDepth: 16)
        let popupSettings = PlaybackSettingsStore(defaults: popupDefaults)
        popupSettings.wifiStreamQuality = .kbps320
        popupSettings.cellularStreamQuality = .kbps320
        let popupPlayer = AudioPlayerService(playbackSettings: popupSettings, activateAudioSession: { _ in })
        popupPlayer.currentSong = navidromeSong
        popupPlayer.activeTranscodePlan = .transcode(bitRateKbps: 320, format: .mp3)
        // 核对弹窗的决定(给哪几个选项、哪个是当前的),不读建好的 `CPAlertTemplate`:带 CarPlay 权限的构建里
        // 车机框架会按 `CPAlertTemplate.maximumActionCount` 截掉多出来的按钮。
        let switching = delegate.audioQualityPopupPresentation(
            for: navidromeSong, sourcesStore: popupSources, sourceManager: AppServices.shared.sourceManager,
            player: popupPlayer, maximumActionCount: 3
        )
        XCTAssertEqual(switching.actions.map { $0.title }, [
            StreamQualityPreference.original.displayName,
            "✓ \(StreamQualityPreference.kbps320.displayName)",
            StreamQualityPreference.kbps128.displayName,
        ])
        XCTAssertEqual(switching.actions.map { $0.isCancelStyle }, [false, true, false])
        let switchingPopup = delegate.audioQualityPopupTemplate(
            for: navidromeSong, sourcesStore: popupSources, player: popupPlayer, maximumActionCount: 3)
        XCTAssertFalse(switchingPopup.actions.isEmpty)
        song.id = "carplay-spec-next"
        song.sampleRate = 44_100
        song.bitDepth = 16
        player.currentSong = song
        player.activeTranscodePlan = .original
        XCTAssertEqual(topTitle(.specs), "FLAC · 16/44.1 · 2304k")
        XCTAssertEqual(topTitle(.badgeAndSpecs), "\(AudioQuality.lossless.displayName) · 16/44.1")
        XCTAssertNotEqual(hiResBadgeImage, try buttonPNG(.audioBadge))
        settings.configuration.topRightAudioInfoStyle = .specs
        settings.configuration.topRightAction = .hidden
        delegate.refreshNowPlayingButtons()
        XCTAssertFalse(CPNowPlayingTemplate.shared.isUpNextButtonEnabled)
        settings.configuration.topRightAction = .queue
        settings.configuration.customNowPlayingButtons = [.queue, .audioQuality, .audioBitRate]
        delegate.refreshNowPlayingButtons()
        XCTAssertTrue(CPNowPlayingTemplate.shared.isUpNextButtonEnabled)
        // 标题留空,车机画系统的列表图标(#423)。
        XCTAssertEqual(CPNowPlayingTemplate.shared.upNextTitle, "")
        XCTAssertEqual(CPNowPlayingTemplate.shared.nowPlayingButtons.count, 2)
        settings.configuration.topRightAction = .more
        delegate.refreshNowPlayingButtons()
        XCTAssertEqual(CPNowPlayingTemplate.shared.upNextTitle, String(localized: "more"))
    }

    func testSongActionsMatchLibraryMembershipAndRecommendationState() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let delegate = CarPlaySceneDelegate()
        let catalogSong = Song(id: UUID().uuidString, title: "山谷回声", fileFormat: .aac,
                               filePath: String(UInt64.random(in: 1...UInt64.max)), sourceID: AppleMusicLibraryIdentity.sourceID)
        let sheet = delegate.songActionsTemplate(for: catalogSong, library: library)
        let catalogActions = sheet.actions
        XCTAssertEqual(sheet.userInfo as? String, catalogSong.id)
        XCTAssertEqual(catalogActions.map(\.title), [String(localized: "apple_music_add_to_library"),
                                                    String(localized: "carplay_radio_and_recommendations"), String(localized: "cancel")])
        XCTAssertEqual(catalogActions.last?.style, .cancel)
        let recommendations = delegate.songActionsTemplate(for: catalogSong, library: library, recommendationsOnly: true)
        XCTAssertEqual(recommendations.actions.map(\.title), [String(localized: "start_song_radio"),
                                                             String(localized: "carplay_suggest_less"), String(localized: "cancel")])
        XCTAssertEqual(recommendations.actions.last?.style, .cancel)

        let localSong = Song(id: UUID().uuidString, title: "暮色航线", fileFormat: .flac,
                             filePath: "fixture.flac", sourceID: "fixture")
        library.addSongs([localSong])
        let titles = { delegate.songActionsTemplate(for: localSong, library: library).actions.map(\.title) }
        XCTAssertEqual(titles(), [String(localized: "start_song_radio"), String(localized: "carplay_suggest_less"), String(localized: "cancel")])
        library.setDisliked(songID: localSong.id, isDisliked: true)
        XCTAssertEqual(titles(), [String(localized: "start_song_radio"), String(localized: "carplay_restore_recommendations"), String(localized: "cancel")])
    }

    func testLayoutOnlyEditsDoNotInvalidateCatalogInputs() throws {
        let suite = "CarPlayLiveKindsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = CarPlaySettingsStore(defaults: defaults)
        let model = CarPlayEditorModel(settings: settings)
        let invalidations = Mutex(0)
        withObservationTracking {
            _ = settings.liveKinds
        } onChange: {
            invalidations.withLock { $0 += 1 }
        }
        let id = try XCTUnwrap(model.configuration.blocks.first { $0.kind == .forYou }?.id)
        for index in 1...60 {
            model.update(id) { $0.itemLimit = index; $0.columns = index % 3 + 2 }
            model.flush()
        }
        model.move(id, before: nil)
        model.flush()
        XCTAssertEqual(invalidations.withLock { $0 }, 0)
        model.update(id) { $0.isVisible = false }
        model.flush()
        XCTAssertEqual(invalidations.withLock { $0 }, 1)
        XCTAssertFalse(settings.liveKinds.contains(.forYou))
    }

    func testContinuousEditsSaveOnlyOnCompletionEvenWhenGesturePauses() async throws {
        let suite = "CarPlayContinuousSaveTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = CarPlaySettingsStore(defaults: defaults)
        let model = CarPlayEditorModel(settings: settings)
        let original = model.configuration
        let id = try XCTUnwrap(original.blocks.first?.id)
        model.continuousChange(true)
        for limit in 10...40 { model.update(id) { $0.itemLimit = limit } }
        XCTAssertEqual(model.configuration.blocks.first?.itemLimit, 40)
        XCTAssertEqual(model.previewConfiguration, original)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(settings.configuration, original)
        XCTAssertEqual(model.previewConfiguration.blocks.first?.itemLimit, 40)
        model.update(id) { $0.itemLimit = 50 }
        model.continuousChange(false)
        XCTAssertEqual(model.previewConfiguration, model.configuration)
        XCTAssertEqual(CarPlaySettingsStore(defaults: defaults).configuration.blocks.first?.itemLimit, 50)
        model.undo()
        XCTAssertEqual(model.configuration, original)
        XCTAssertEqual(model.previewConfiguration, original)
    }

    func testRemoveAndRestoreDefaultsCanBeUndoneAndPersisted() throws {
        let suite = "CarPlayRestoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = CarPlaySettingsStore(defaults: defaults)
        let model = CarPlayEditorModel(settings: settings)
        model.add(.custom)
        let id = try XCTUnwrap(model.selectedID)
        model.update(id) { $0.title = "出发就听" }
        let custom = model.configuration
        settings.savedLayouts = [.init(name: "我的布局", configuration: custom)]
        model.remove(id)
        XCTAssertFalse(model.configuration.blocks.contains { $0.id == id })
        model.undo()
        XCTAssertEqual(model.configuration, custom)
        model.change { $0.tabs = [.init(id: "only", kind: .songs)]; $0.customNowPlayingButtons = [] }
        let modified = model.configuration
        model.restoreDefaults()
        model.flush()
        XCTAssertEqual(CarPlaySettingsStore(defaults: defaults).configuration, .recommended)
        XCTAssertEqual(settings.savedLayouts.first?.configuration, custom)
        model.undo()
        XCTAssertEqual(model.configuration, modified)
        model.redo()
        XCTAssertEqual(model.configuration, .recommended)
        model.removeTab("tab.radio")
        XCTAssertFalse(model.configuration.tabs.contains { $0.kind == .radio })
        model.undo()
        XCTAssertEqual(model.configuration, .recommended)
    }

    func testNowPlayingButtonsPersistUndoAndRenderWithinNativeImageBudget() async throws {
        let suite = "CarPlayButtonsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = CarPlaySettingsStore(defaults: defaults)
        let model = CarPlayEditorModel(settings: settings)
        model.change { $0.setNowPlayingButtons([.audioQuality, .like, .album], isSpokenWord: false) }
        model.undo()
        XCTAssertEqual(model.configuration.nowPlayingButtons(isSpokenWord: false).count, 5)
        model.redo()
        model.flush()
        XCTAssertEqual(CarPlaySettingsStore(defaults: defaults).configuration.nowPlayingButtons(isSpokenWord: false), [.audioQuality, .like, .album])

        let qualityBadges: [([String], UIImage)] = [["Hi", "Res"], ["DSD"], ["FLAC", "24/96"], ["2304", "kbps"], ["16bit", "44.1kHz"], ["DSF", "DSD256"], ["ALAC"], ["—"]]
            .map { ($0, CarPlaySceneDelegate.audioQualityButtonImage($0, scale: 2)) }
        // 速度键自己写字(#423),最宽的「0.75×」「1.25×」也不能被裁。
        let rateBadges: [([String], UIImage)] = SpokenWordPlaybackRatePolicy.presets
            .map { ([SpokenWordPlaybackRatePolicy.label(for: $0)], CarPlaySceneDelegate.playbackRateButtonImage($0, scale: 2)) }
        for (lines, image) in qualityBadges + rateBadges {
            XCTAssertEqual(image.size, CPNowPlayingButtonMaximumImageSize)
            XCTAssertEqual(image.renderingMode, .alwaysTemplate)
            let bitmap = try XCTUnwrap(image.cgImage)
            let width = bitmap.width, height = bitmap.height
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let context = try XCTUnwrap(CGContext(data: &bytes, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(bitmap, in: CGRect(x: 0, y: 0, width: width, height: height))
            let border = (0..<width).map { bytes[$0 * 4 + 3] }
                + (0..<width).map { bytes[((height - 1) * width + $0) * 4 + 3] }
                + (0..<height).map { bytes[$0 * width * 4 + 3] }
                + (0..<height).map { bytes[($0 * width + width - 1) * 4 + 3] }
            XCTAssertTrue(border.allSatisfy { $0 == 0 }, "Quality badge must not clip at the system image boundary")
            XCTAssertTrue(stride(from: 3, to: bytes.count, by: 4).contains { bytes[$0] > 0 }, "Badge must contain visible text")
            let attachment = XCTAttachment(image: image.withRenderingMode(.alwaysOriginal))
            attachment.name = "CarPlay-quality-" + lines.joined(separator: "-").replacingOccurrences(of: "/", with: "-")
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let delegate = CarPlaySceneDelegate()
        XCTAssertTrue(delegate.makeNowPlayingButton(.audioQuality) is CPNowPlayingImageButton)
        // 系统的 CPNowPlayingPlaybackRateButton 暂停时写「0x」(#423),三颗调速键都是自己画的。
        for action in [CarPlayNowPlayingAction.playbackRate, .slowerPlaybackRate, .fasterPlaybackRate] {
            XCTAssertTrue(delegate.makeNowPlayingButton(action) is CPNowPlayingImageButton)
        }
        try await render(List {
            CarPlayNowPlayingButtonsEditor(model: model, isSpokenWord: .constant(false))
        }.environment(\.editMode, .constant(.active)), size: CGSize(width: 390, height: 520), name: "CarPlay-buttons-editor")

        for spoken in [false, true] {
            let canvas = CarPlayEditorCanvas(blocks: [], configuration: CarPlayLayoutConfiguration(), selectedID: nil,
                editing: false, playerPage: true, wide: false,
                previewItem: CarPlayHomeItem(id: "song", title: "公路音乐", subtitle: "歌手 · 专辑", symbol: "music.note", target: .nowPlaying),
                select: { _ in }, activate: { _ in }, drop: { _, _, _ in false }, addContent: { _ in },
                spokenWordPlaybackPreview: spoken)
            try await render(canvas, size: CGSize(width: 800, height: 450), name: "CarPlay-five-buttons-\(spoken)")
        }
    }

    func testCanvasRendersMixedLayoutsAndFocusedPlayback() async throws {
        var cards = CarPlayLayoutBlock(id: "cards", kind: .custom, style: .cards)
        cards.title = "出发就听"
        cards.columns = 3
        var list = CarPlayLayoutBlock(id: "list", kind: .recentlyAdded, style: .list)
        list.title = "最近加入"
        let items = [
            CarPlayHomeItem(id: "1", title: "公路音乐", subtitle: "36 首歌曲", symbol: "music.note.list", target: .unavailable),
            CarPlayHomeItem(id: "2", title: "周末现场 · 长标题换行", subtitle: "音乐 / 演唱会", symbol: "folder.fill", target: .unavailable),
            CarPlayHomeItem(id: "3", title: "夜间电台", subtitle: "Ambient Radio", symbol: "radio", target: .unavailable)
        ]
        let blocks = [CarPlayHomeBlock(configuration: cards, items: items),
                      CarPlayHomeBlock(configuration: list, items: Array(items.prefix(2)))]
        var config = CarPlayLayoutConfiguration()
        config.blocks = [cards, list]
        let canvas = CarPlayEditorCanvas(blocks: blocks, configuration: config, selectedID: "cards", editing: true,
                                         playerPage: false, wide: false, previewItem: nil,
                                         select: { _ in }, activate: { _ in }, drop: { _, _, _ in false }, addContent: { _ in })
        try await render(canvas, size: CGSize(width: 1000, height: 600), name: "CarPlay-canvas-edit")
        let preview = CarPlayEditorCanvas(blocks: blocks, configuration: config, selectedID: nil, editing: false,
                                          playerPage: false, wide: true, previewItem: nil,
                                          select: { _ in }, activate: { _ in }, drop: { _, _, _ in false }, addContent: { _ in })
        try await render(preview, size: CGSize(width: 1120, height: 480), name: "CarPlay-canvas-wide")
        for style in [CarPlayVisualStyle.wall, .capsules] {
            var menuConfig = config
            menuConfig.applyVisualStyle(style)
            menuConfig.tabs = [.init(id: "playlists", kind: .playlists)]
            let menu = CarPlayEditorCanvas(blocks: [], configuration: menuConfig, selectedID: nil, editing: false,
                playerPage: false, wide: false, previewItem: nil, select: { _ in }, activate: { _ in },
                drop: { _, _, _ in false }, addContent: { _ in }, catalog: .init(entries: [.playlist: items]))
            try await render(menu, size: CGSize(width: 800, height: 480), name: "CarPlay-playlists-menu-\(style.rawValue)")
        }
        config.minimalNowPlaying = true
        let player = CarPlayEditorCanvas(blocks: [], configuration: config, selectedID: nil, editing: false,
                                         playerPage: true, wide: false, previewItem: items[1],
                                         select: { _ in }, activate: { _ in }, drop: { _, _, _ in false }, addContent: { _ in })
        try await render(player, size: CGSize(width: 800, height: 480), name: "CarPlay-focused-player")
    }

    func testEditorRendersAtPhoneAndTabletWidthsWithoutChangingPreferences() async throws {
        let suite = "CarPlayRenderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = CarPlaySettingsStore(defaults: defaults)
        let original = settings.configuration
        try await render(NavigationStack { CarPlaySettingsView(settings: settings) }, size: CGSize(width: 390, height: 844), name: "CarPlay-editor-phone")
        try await render(NavigationStack { CarPlaySettingsView(settings: settings) }, size: CGSize(width: 1194, height: 834), name: "CarPlay-editor-tablet")
        try await render(NavigationStack { CarPlaySettingsView(settings: settings, showsLibrary: true) }, size: CGSize(width: 390, height: 844), name: "CarPlay-style-library")
        let model = CarPlayEditorModel(settings: settings)
        model.select(try XCTUnwrap(model.configuration.blocks.first?.id))
        try await render(NavigationStack { CarPlaySettingsView(settings: settings, model: model) }, size: CGSize(width: 390, height: 844), name: "CarPlay-module-inspector")
        try await render(CarPlayModulePicker(model: model, close: {}), size: CGSize(width: 390, height: 660), name: "CarPlay-add-module")
        let homeModel = CarPlayEditorModel(settings: settings)
        homeModel.selectTab("tab.home")
        for scheme in [ColorScheme.light, .dark] {
            try await render(NavigationStack { CarPlaySettingsView(settings: settings, model: homeModel) },
                size: CGSize(width: 390, height: 844), name: "CarPlay-home-editor-\(scheme)", scheme: scheme)
        }
        XCTAssertEqual(settings.configuration, original)
    }

    func testContinuousEditingUndoReorderVisibilityAndPersistence() throws {
        let suite = "CarPlayInteractionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = CarPlaySettingsStore(defaults: defaults)
        let model = CarPlayEditorModel(settings: settings)
        let original = model.configuration
        let id = try XCTUnwrap(original.blocks.first?.id)
        model.select(id)
        XCTAssertTrue(model.inspectorVisible)
        model.continuousChange(true)
        for limit in 1...60 { model.update(id) { $0.itemLimit = limit } }
        model.continuousChange(false)
        XCTAssertEqual(model.selected?.itemLimit, 60)
        model.undo()
        XCTAssertEqual(model.configuration, original, "A slider gesture must undo in one step")
        model.redo()
        XCTAssertEqual(model.selected?.itemLimit, 60)
        model.update(id) { $0.isVisible = false }
        model.move(id, before: nil)
        XCTAssertEqual(model.configuration.blocks.last?.id, id)
        XCTAssertFalse(try XCTUnwrap(model.configuration.blocks.last).isVisible)
        let snapshot = model.configuration
        XCTAssertFalse(model.drop(["carplay-block:deleted"], before: id))
        XCTAssertEqual(model.configuration, snapshot)
        model.flush()
        let restored = CarPlaySettingsStore(defaults: defaults)
        XCTAssertEqual(restored.configuration, model.configuration)
        model.undo()
        XCTAssertEqual(model.configuration.blocks.first?.id, id)
    }

    func testRecentlyAddedGroupsWholeAlbumsBeforeApplyingTheItemLimit() throws {
        let albums = [Album(id: "large", title: "长途旅行", artistName: "纸船乐队"),
                      Album(id: "second", title: "河岸", artistName: "晨光乐队")]
        var songs = (1...120).map { track in
            var song = Song(id: "large-\(track)", title: "旅程 \(track)", albumID: "large",
                fileFormat: .flac, filePath: "\(track).flac", sourceID: "test", dateAdded: Date(timeIntervalSince1970: 300))
            song.trackNumber = track
            return song
        }
        songs.append(Song(id: "second-track", title: "河岸清晨", albumID: "second", fileFormat: .flac,
            filePath: "second.flac", sourceID: "test", dateAdded: Date(timeIntervalSince1970: 200)))
        songs.append(Song(id: "single", title: "远方来信", fileFormat: .flac,
            filePath: "single.flac", sourceID: "test", dateAdded: Date(timeIntervalSince1970: 100)))
        let snapshot = CarPlayEditorCatalog.project(.init(songs: Array(songs.reversed()), albums: albums,
            playlists: [], memberships: [:], stations: [], artistNames: .defaultValue))
        var block = CarPlayLayoutBlock(id: "recent", kind: .recentlyAdded)
        block.itemLimit = 2
        block.playsImmediately = false
        var configuration = CarPlayLayoutConfiguration()
        configuration.blocks = [block]
        let items = try XCTUnwrap(snapshot.blocks(for: configuration).first?.items)
        XCTAssertEqual(items.map(\.title), ["长途旅行", "河岸"])
        XCTAssertEqual(items.compactMap { item -> String? in
            guard case .album(let id, let directly) = item.target, !directly else { return nil }
            return id
        }, ["large", "second"])
        XCTAssertEqual(snapshot.albumSongs["large"], (1...120).map { "large-\($0)" })
        XCTAssertEqual(snapshot.detail(for: items[0]).prefix(3).map(\.id), ["large-1", "large-2", "large-3"])
        block.itemLimit = 3
        block.playsImmediately = true
        configuration.blocks = [block]
        let expanded = try XCTUnwrap(snapshot.blocks(for: configuration).first?.items)
        XCTAssertEqual(expanded.compactMap { item -> String? in
            guard case .album(let id, let directly) = item.target, directly else { return nil }
            return id
        }, ["large", "second"])
        guard case .song(let singleID, let singleQueue) = try XCTUnwrap(expanded.last).target else {
            return XCTFail("The albumless single must remain playable")
        }
        XCTAssertEqual(singleID, "single")
        XCTAssertEqual(singleQueue, ["single"])
        block.recentlyAddedGrouping = .songs
        configuration.blocks = [block]
        XCTAssertTrue(snapshot.blocks(for: configuration)[0].items.allSatisfy {
            if case .song = $0.target { true } else { false }
        })
    }

    func testRecentlyAddedAlbumDatesKeepSinglesAndExcludeSpokenWordAlbums() {
        let albums = [Album(id: "a", title: "同名专辑", artistName: "甲"),
                      Album(id: "b", title: "同名专辑", artistName: "乙"),
                      Album(id: "spoken", title: "旅途故事"), Album(id: "empty", title: "未加载"),
                      Album(id: "untitled", title: " ")]
        func song(_ id: String, album: String?, added: TimeInterval) -> Song {
            Song(id: id, title: id, albumID: album, fileFormat: .flac, filePath: id + ".flac",
                 sourceID: "test", dateAdded: Date(timeIntervalSince1970: added))
        }
        var old = song("old", album: "a", added: 1_000)
        old.serverDateAdded = Date(timeIntervalSince1970: 500)
        old.serverAlbumDateAdded = Date(timeIntervalSince1970: 10)
        var newer = song("new", album: "b", added: 5)
        newer.serverDateAdded = Date(timeIntervalSince1970: 20)
        let songs = [old, newer, song("single", album: nil, added: 30),
                     song("dangling", album: "missing", added: 30), song("no-title", album: "untitled", added: 30),
                     song("chapter", album: "spoken", added: 2_000), song("mixed-chapter", album: "a", added: 3_000)]
        let input = CarPlayEditorCatalog.Input(songs: songs, albums: albums, playlists: [], memberships: [:],
            stations: [], artistNames: .defaultValue, spokenWordSongIDs: ["chapter", "mixed-chapter"])
        let snapshot = CarPlayEditorCatalog.project(input)
        XCTAssertEqual(snapshot.recentAlbums.map(\.id), ["recent.song:dangling", "recent.song:no-title", "recent.song:single", "recent.album:b", "recent.album:a"])
        XCTAssertEqual(snapshot.recentAlbums.suffix(2).map(\.subtitle), ["乙", "甲"])
        var reversed = input
        reversed.songs.reverse()
        reversed.albums.reverse()
        XCTAssertEqual(CarPlayEditorCatalog.project(reversed).recentAlbums.map(\.id), snapshot.recentAlbums.map(\.id))
        XCTAssertFalse(snapshot.recent.contains { $0.id == "chapter" || $0.id == "mixed-chapter" })
    }

    func testRecentlyAddedGroupingPersistsAndUndoesWithoutReplacingCustomContent() throws {
        let suite = "CarPlayRecentTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        CarPlayLayoutConfiguration().save(to: defaults)
        let model = CarPlayEditorModel(settings: CarPlaySettingsStore(defaults: defaults))
        let id = try XCTUnwrap(model.configuration.blocks.first { $0.kind == .recentlyAdded }?.id)
        model.update(id) { $0.recentlyAddedGrouping = .songs }
        model.flush()
        XCTAssertEqual(CarPlaySettingsStore(defaults: defaults).configuration.blocks.first { $0.id == id }?.recentlyAddedGrouping, .songs)
        model.undo()
        XCTAssertEqual(model.configuration.blocks.first { $0.id == id }?.recentlyAddedGrouping, .albums)
        model.redo()
        XCTAssertEqual(model.configuration.blocks.first { $0.id == id }?.recentlyAddedGrouping, .songs)
        model.update(id) {
            $0.usesCustomContent = true
            $0.items = [.init(id: "saved", kind: .song, targetID: "unavailable", title: "保留曲目")]
            $0.recentlyAddedGrouping = .albums
        }
        let projected = CarPlayEditorCatalog.Snapshot().blocks(for: model.configuration)
        XCTAssertEqual(projected.first { $0.id == id }?.items.map(\.id), ["saved"])
        XCTAssertEqual(projected.first { $0.id == id }?.items.first?.title, "保留曲目")
    }

    func testLargeLibraryProjectionIsReusedAcrossCanvasEdits() async throws {
        let suite = "CarPlayPerformanceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = CarPlayEditorModel(settings: CarPlaySettingsStore(defaults: defaults))
        let songs = (0..<20_000).map { index in
            Song(id: "s\(index)", title: "Track \(index)", artistName: "Artist", fileFormat: .flac, filePath: "/\(index).flac", sourceID: "test")
        }
        let catalog = CarPlayEditorCatalog()
        catalog.load(.init(songs: songs, albums: [], playlists: [], memberships: [:], stations: [], artistNames: .defaultValue))
        await catalog.waitForLoad()
        XCTAssertEqual(catalog.snapshot.searchItems[.song]?.count, 20_000)
        let projectionCount = catalog.projectionCount
        let id = try XCTUnwrap(model.configuration.blocks.first?.id)
        let start = ContinuousClock.now
        for index in 0..<200 {
            model.select(id)
            model.update(id) { $0.itemLimit = index % 60 + 1; $0.columns = index % 5 + 2 }
            let blocks = catalog.snapshot.blocks(for: model.configuration)
            XCTAssertLessThanOrEqual(blocks.flatMap(\.items).count, 180)
        }
        let duration = start.duration(to: .now)
        XCTAssertEqual(catalog.projectionCount, projectionCount, "Editing must not rebuild the source catalog")
        XCTAssertEqual(projectionCount, 1)
        model.flush()
        let attachment = XCTAttachment(string: "20,000 songs; 200 edits; source projections=\(projectionCount); edit duration=\(duration)")
        attachment.name = "CarPlay-editor-projection-performance"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testLatestCatalogWinsAndUnavailableContentKeepsItsIdentity() async {
        let catalog = CarPlayEditorCatalog()
        let first = Song(id: "same", title: "Old", fileFormat: .mp3, filePath: "/one.mp3", sourceID: "test")
        var updated = first
        updated.title = "Renamed"
        catalog.load(.init(songs: [first], albums: [], playlists: [], memberships: [:], stations: [], artistNames: .defaultValue))
        catalog.load(.init(songs: [updated], albums: [], playlists: [], memberships: [:], stations: [], artistNames: .defaultValue))
        await catalog.waitForLoad()
        XCTAssertEqual(catalog.snapshot.searchItems[.song]?.first?.title, "Renamed")
        XCTAssertEqual(catalog.projectionCount, 1)
        let saved = CarPlayLayoutItem(id: "pinned", kind: .song, targetID: "missing", title: "Keep me")
        let resolved = catalog.snapshot.resolve(saved, directly: true)
        XCTAssertEqual(resolved.id, saved.id)
        XCTAssertEqual(resolved.title, saved.title)
        XCTAssertFalse(resolved.enabled)
    }

    func testCustomNowPlayingContentKeepsIdentityAndCanBeRemoved() throws {
        let suite = "CarPlayContentTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = CarPlayEditorModel(settings: CarPlaySettingsStore(defaults: defaults))
        model.add(.custom)
        let blockID = try XCTUnwrap(model.selectedID)
        let item = CarPlayLayoutItem(kind: .nowPlaying, targetID: "nowPlaying", title: "正在播放")
        XCTAssertTrue(model.addContent(item, to: blockID, resolved: []))
        let savedID = try XCTUnwrap(model.selected?.items.first?.id)
        let catalog = CarPlayEditorCatalog.Snapshot()
        let playing = CarPlayHomeItem(id: "nowPlaying", title: "正在播放", subtitle: "Track", target: .nowPlaying)
        let resolved = try XCTUnwrap(catalog.blocks(for: model.configuration, nowPlaying: playing).first { $0.id == blockID })
        let content = try XCTUnwrap(resolved.items.first)
        XCTAssertEqual(content.id, savedID)
        XCTAssertEqual(content.subtitle, "Track")
        XCTAssertFalse(model.addContent(item, to: blockID, resolved: resolved.items))
        model.removeContent(content, from: blockID, resolved: resolved.items)
        XCTAssertTrue(try XCTUnwrap(model.selected).items.isEmpty)
        model.undo()
        XCTAssertEqual(model.selected?.items.first?.id, savedID)
        let stopped = try XCTUnwrap(catalog.blocks(for: model.configuration).first { $0.id == blockID }?.items.first)
        XCTAssertEqual(stopped.id, savedID)
        XCTAssertFalse(stopped.enabled)
    }

    func testNativeCoverRowsKeepSquareArtworkTitlesAndTapTargets() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("New row elements require iOS 26") }
        let delegate = CarPlaySceneDelegate()
        var selected = [Int]()
        let entries = (0..<3).map { index in
            CarPlaySceneDelegate.CollectionEntry(title: "Playlist \(index)", subtitle: "\(index) songs",
                symbol: index == 0 ? "music.note" : "music.note.list", enabled: index != 2) { selected.append(index) }
        }
        let row = delegate.imageRow(entries, style: .covers)
        XCTAssertEqual(row.elements.count, 3)
        for (index, element) in row.elements.enumerated() {
            let element = try XCTUnwrap(element as? CPListImageRowItemRowElement)
            XCTAssertEqual(element.title, entries[index].title)
            XCTAssertEqual(element.subtitle, entries[index].subtitle)
            XCTAssertEqual(element.image.size.width, element.image.size.height)
            XCTAssertEqual(element.isEnabled, entries[index].enabled)
        }
        for index in [1, 2] {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                row.listImageRowHandler?(row, index) { continuation.resume() }
            }
        }
        XCTAssertEqual(selected, [1], "An unavailable card must not invoke its action")
        let legacyCard = delegate.imageRow(entries, style: .cards)
        XCTAssertFalse(try XCTUnwrap(legacyCard.elements.first as? CPListImageRowItemCardElement).showsImageFullHeight)
    }

    func testNativeArtworkHasConsistentInsetsAdaptiveContrastAndUndistortedCrop() throws {
        let delegate = CarPlaySceneDelegate()
        let sizes = ["folder", "music.note", "music.note.list", "square.stack"].map { symbol in
            delegate.collectionItem(.init(title: symbol, symbol: symbol, action: {})).image?.size
        }
        XCTAssertTrue(sizes.allSatisfy { $0 == CPListItem.maximumImageSize }, "CarPlay image sizes: \(sizes)")
        let placeholder = CarPlayTemplateImages.placeholder("music.note.list", side: 100, scale: 1)
        let light = try XCTUnwrap(placeholder.imageAsset?.image(with: UITraitCollection(userInterfaceStyle: .light)))
        let dark = try XCTUnwrap(placeholder.imageAsset?.image(with: UITraitCollection(userInterfaceStyle: .dark)))
        XCTAssertNotEqual(light.pngData(), dark.pngData())
        let symbol = CarPlayTemplateImages.placeholder("circle.fill", side: 100, scale: 1)
        let daySymbol = try XCTUnwrap(symbol.imageAsset?.image(with: UITraitCollection(userInterfaceStyle: .light)))
        let nightSymbol = try XCTUnwrap(symbol.imageAsset?.image(with: UITraitCollection(userInterfaceStyle: .dark)))
        XCTAssertLessThan(pixel(daySymbol, x: 50, y: 50)[0], 30)
        XCTAssertGreaterThan(pixel(nightSymbol, x: 50, y: 50)[0], 225)
        for (name, image) in [("CarPlay-placeholder-light", light), ("CarPlay-placeholder-dark", dark)] {
            let attachment = XCTAttachment(image: image); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        }
        XCTAssertEqual(pixel(light, x: 0, y: 0)[3], 255); XCTAssertEqual(pixel(dark, x: 0, y: 0)[3], 255)
        let fixture = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 100)).image { context in
            UIColor.green.setFill(); context.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
            UIColor.red.setFill(); context.cgContext.fillEllipse(in: CGRect(x: 80, y: 30, width: 40, height: 40))
        }
        let square = CarPlayTemplateImages.square(fixture, side: 100, scale: 1)
        XCTAssertEqual(square.size, light.size)
        XCTAssertGreaterThan(pixel(square, x: 35, y: 50)[0], 240, "Center crop must preserve the circle's horizontal radius")
        XCTAssertGreaterThan(pixel(square, x: 50, y: 35)[0], 240, "Center crop must preserve the circle's vertical radius")
        XCTAssertGreaterThan(pixel(square, x: 20, y: 50)[1], 240)
    }

    func testNativeSearchButtonDoesNotRequireAnAssistantRowAndRejectsMusicKitURLs() {
        let delegate = CarPlaySceneDelegate()
        let template = CPListTemplate(title: "Library", sections: [])
        var configuration = CarPlayLayoutConfiguration()
        delegate.configureNavigation(on: template, configuration: configuration, isTabRoot: true)
        XCTAssertTrue(template.trailingNavigationBarButtons.isEmpty, "Tab roots do not support custom navigation buttons")
        if #available(iOS 26.0, *) { XCTAssertEqual(template.headerGridButtons?.count ?? 0, 0, "Search no longer takes a row of its own above tab roots") }
        delegate.configureNavigation(on: template, configuration: configuration)
        XCTAssertNil(template.assistantCellConfiguration)
        XCTAssertEqual(template.trailingNavigationBarButtons.count, 1)
        configuration.blocks.append(.init(id: "siri", kind: .siri))
        delegate.configureNavigation(on: template, configuration: configuration)
        if #available(iOS 26.0, *) {
            XCTAssertNil(template.assistantCellConfiguration)
            XCTAssertEqual(template.trailingNavigationBarButtons.count, 2)
            delegate.configureNavigation(on: template, configuration: configuration, isTabRoot: true)
            XCTAssertEqual(template.headerGridButtons?.count, 1)
            XCTAssertTrue(template.trailingNavigationBarButtons.isEmpty)
        }
        configuration.siriPresentation = .row
        delegate.configureNavigation(on: template, configuration: configuration)
        XCTAssertNotNil(template.assistantCellConfiguration)
        XCTAssertEqual(template.trailingNavigationBarButtons.count, 1)
        XCTAssertNil(AppleMusicSongArtwork.httpReference("musicKit://artwork/123"))
        XCTAssertNil(AppleMusicSongArtwork.httpReference("file:///artwork.jpg"))
        XCTAssertNil(AppleMusicSongArtwork.httpReference("https:///"))
        XCTAssertEqual(AppleMusicSongArtwork.httpReference("https://example.com/cover.jpg"), "https://example.com/cover.jpg")
    }

    func testMainMenuEditingPersistsAndProjectsToNativeTabs() async throws {
        let suite = "CarPlayMenuTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = CarPlayEditorModel(settings: CarPlaySettingsStore(defaults: defaults))
        let initial = model.configuration
        XCTAssertFalse(model.homeEditorVisible)
        model.selectTab("tab.home")
        XCTAssertTrue(model.homeEditorVisible)
        model.select(try XCTUnwrap(model.selectedID))
        XCTAssertTrue(model.inspectorVisible)
        model.selectTab("tab.library")
        XCTAssertFalse(model.homeEditorVisible)
        XCTAssertFalse(model.inspectorVisible)
        model.showMainMenu()
        XCTAssertEqual(model.configuration, initial)
        model.toggleTab(try XCTUnwrap(model.configuration.tabs.first { $0.kind == .radio }))
        XCTAssertTrue(model.addTab(.collection, content: .init(kind: .playlist, targetID: "commute", title: "Commute")))
        let id = try XCTUnwrap(model.selectedTabID)
        model.renameTab(id, title: "出发就听")
        XCTAssertTrue(model.dropTab(["carplay-tab:" + id], before: "tab.home"))
        XCTAssertEqual(model.visibleTabs.first?.id, id)
        model.undo()
        XCTAssertEqual(model.visibleTabs.last?.id, id)
        model.redo()
        model.flush()
        XCTAssertEqual(CarPlaySettingsStore(defaults: defaults).configuration, model.configuration)
        let delegate = CarPlaySceneDelegate()
        let tabs = delegate.makeRootTabBar(configuration: model.configuration)
        XCTAssertEqual(tabs.templates.map(\.tabTitle), model.visibleTabs.map { Optional($0.displayTitle) })
        XCTAssertEqual(tabs.templates.count, model.visibleTabs.count)
        XCTAssertLessThanOrEqual(tabs.templates.count, model.maximumTabCount)
        model.showMainMenu()
        try await render(NavigationStack { CarPlaySettingsView(settings: model.settings, model: model) },
            size: CGSize(width: 390, height: 844), name: "CarPlay-main-menu-editor")
    }

    func testNavigationAndArtworkPoliciesStayInsideSystemBudgets() {
        XCTAssertEqual(CarPlayNavigationStackPolicy.action(currentDepth: 1), .push)
        XCTAssertEqual(CarPlayNavigationStackPolicy.action(currentDepth: 4), .push)
        XCTAssertEqual(CarPlayNavigationStackPolicy.action(currentDepth: 5), .replaceTop)
        XCTAssertEqual(CarPlayNavigationStackPolicy.action(currentDepth: 6), .resetToRoot)
        XCTAssertTrue(CarPlayArtworkLoadPolicy.shouldLoad(index: 0))
        XCTAssertTrue(CarPlayArtworkLoadPolicy.shouldLoad(index: 63))
        XCTAssertFalse(CarPlayArtworkLoadPolicy.shouldLoad(index: 64))
        XCTAssertFalse(CarPlayArtworkLoadPolicy.shouldLoad(index: -1))
    }

    private actor ArtworkDecodeProbe {
        var active = 0, maximumActive = 0
        func load() async -> UIImage? {
            active += 1; maximumActive = max(maximumActive, active)
            defer { active -= 1 }
            try? await Task.sleep(for: .milliseconds(20))
            return UIImage()
        }
    }

    func testCarPlayArtworkSchedulerSerializesDecodeWork() async {
        let scheduler = CarPlayArtworkScheduler(minimumCooldown: 0, maximumCooldown: 0, dynamicCooldownMultiplier: 0)
        let probe = ArtworkDecodeProbe()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<12 { group.addTask { _ = await scheduler.image { await probe.load() } } }
        }
        let maximumActive = await probe.maximumActive
        XCTAssertEqual(maximumActive, 1)
    }

    private func pixel(_ image: UIImage, x: Int, y: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 100 * 100 * 4)
        let context = CGContext(data: &bytes, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 400,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image.cgImage!, in: CGRect(x: 0, y: 0, width: 100, height: 100))
        let offset = (y * 100 + x) * 4
        return Array(bytes[offset..<offset + 4])
    }

    private actor ArtworkRequestProbe {
        var urls: [URL] = []
        var active = 0
        var maximumActive = 0
        func fetch(_ url: URL) async throws -> Data {
            urls.append(url)
            active += 1
            maximumActive = max(maximumActive, active)
            defer { active -= 1 }
            try await Task.sleep(for: .milliseconds(40))
            if url.path.hasSuffix("i.missing") { throw URLError(.notConnectedToInternet) }
            if url.path.hasSuffix("i.catalog") {
                return Data(#"{"data":[{"relationships":{"catalog":{"data":[{"attributes":{"artwork":{"url":"https://example.com/catalog/{w}x{h}.jpg"}}}]}}}]}"#.utf8)
            }
            return Data(#"{"data":[{"attributes":{"artwork":{"width":null,"height":null,"url":"https://example.com/library/{w}x{h}.jpg"}}}]}"#.utf8)
        }
    }

    func testAppleMusicArtworkUsesExactLibraryResourcesAndCoalescesRequests() async throws {
        let probe = ArtworkRequestProbe()
        let loader = CarPlayAppleMusicArtwork(fetch: { try await probe.fetch($0) }, isAuthorized: { true })
        let images = await withTaskGroup(of: String?.self, returning: [String?].self) { group in
            for _ in 0..<8 { group.addTask { await loader.reference(kind: .songs, id: "i.song", pixelSize: 88) } }
            var results: [String?] = []
            for await result in group { results.append(result) }
            return results
        }
        XCTAssertEqual(images.count, 8)
        XCTAssertTrue(images.allSatisfy { $0 == "https://example.com/library/88x88.jpg" })
        let resized = await loader.reference(kind: .songs, id: "i.song", pixelSize: 320)
        XCTAssertEqual(resized, "https://example.com/library/320x320.jpg")
        let firstRequests = await probe.urls
        XCTAssertEqual(firstRequests.count, 1, "Different thumbnail sizes must share one metadata request")
        XCTAssertEqual(firstRequests.first?.path, "/v1/me/library/songs/i.song")
        let playlist = await loader.reference(kind: .playlists, id: "p.playlist", pixelSize: 160)
        XCTAssertEqual(playlist, "https://example.com/library/160x160.jpg", "Null artwork dimensions must not discard a playlist cover")
        let catalog = await loader.reference(kind: .songs, id: "i.catalog", pixelSize: 100)
        XCTAssertEqual(catalog, "https://example.com/catalog/100x100.jpg")
        for _ in 0..<2 {
            let missing = await loader.reference(kind: .songs, id: "i.missing", pixelSize: 100)
            XCTAssertNil(missing)
        }
        let requests = await probe.urls
        XCTAssertEqual(requests.filter { $0.path.hasSuffix("i.missing") }.count, 1, "Offline misses must not cause repeated requests")
        XCTAssertEqual(requests.filter { $0.path.contains("/playlists/") }.count, 1)
        XCTAssertNil(CarPlayAppleMusicArtwork.resourceURL(kind: .songs, id: "i.song/../../me"))
        XCTAssertNil(CarPlayAppleMusicArtwork.resourceURL(kind: .playlists, id: "i.song"))
        let unauthorized = CarPlayAppleMusicArtwork(fetch: { _ in XCTFail("Unauthorized artwork must not request access or load data"); return Data() }, isAuthorized: { false })
        let denied = await unauthorized.reference(kind: .songs, id: "i.song", pixelSize: 100)
        XCTAssertNil(denied)
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<12 {
                group.addTask { _ = await loader.reference(kind: .songs, id: "i.bound\(index)", pixelSize: 88) }
            }
        }
        let maximumActive = await probe.maximumActive
        XCTAssertLessThanOrEqual(maximumActive, 4)
    }

    func testArtworkCacheUpdatesOnlyMatchingLiveRows() async throws {
        let center = NotificationCenter()
        let updates = CarPlayArtworkUpdates(center: center)
        var owner: NSObject? = NSObject()
        weak var weakOwner = owner
        var refreshes = 0
        updates.bind(owner: try XCTUnwrap(owner), songIDs: ["target"]) { refreshes += 1 }
        center.post(name: .primuseArtworkDidCache, object: "unrelated")
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(refreshes, 0)
        center.post(name: .primuseArtworkDidCache, object: "target")
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(refreshes, 1)
        owner = nil
        XCTAssertNil(weakOwner, "Observing artwork must not retain a removed template row")
        center.post(name: .primuseArtworkDidCache, object: "target")
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(refreshes, 1)

        let delegate = CarPlaySceneDelegate()
        let songID = "carplay-artwork-test-\(UUID().uuidString)"
        let item = delegate.collectionItem(.init(title: "Cached later", artwork: .songReference(id: songID, coverRef: nil), action: {}))
        try await Task.sleep(for: .milliseconds(80))
        let placeholder = item.image?.pngData()
        let projectionCount = CarPlayEditorCatalog.shared.projectionCount
        let fixture = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 100)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
        }
        await MetadataAssetStore.shared.cacheCover(try XCTUnwrap(fixture.pngData()), forSongID: songID)
        for _ in 0..<100 where item.image?.pngData() == placeholder { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotEqual(item.image?.pngData(), placeholder, "A displayed list row must receive artwork cached during playback")
        XCTAssertGreaterThan(pixel(try XCTUnwrap(item.image), x: 50, y: 50)[0], 240)
        XCTAssertEqual(CarPlayEditorCatalog.shared.projectionCount, projectionCount)
    }

    func testSongWithoutCoverReferenceReadsEmbeddedArtworkFromCachedAudio() async throws {
        let source = MusicSource(id: "carplay-embedded-\(UUID().uuidString)", name: "Embedded art", type: .local)
        let manager = SourceManager(sourcesProvider: { [source] })
        let song = Song(id: UUID().uuidString, title: "Embedded cover", fileFormat: .mp3,
                        filePath: "/embedded.mp3", sourceID: source.id)
        await manager.ensureOfflineAudioSnapshot(for: song)
        let url = manager.audioCacheTargetURL(for: song)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let fixture = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 100)).image { context in
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
        }
        var payload = Data([0]) + Data("image/png".utf8) + Data([0, 3, 0])
        payload.append(try XCTUnwrap(fixture.pngData()))
        var frame = Data("APIC".utf8)
        let length = UInt32(payload.count)
        frame.append(contentsOf: [UInt8(length >> 24), UInt8((length >> 16) & 255), UInt8((length >> 8) & 255), UInt8(length & 255), 0, 0])
        frame.append(payload)
        let count = frame.count
        var file = Data([0x49, 0x44, 0x33, 3, 0, 0,
                         UInt8((count >> 21) & 127), UInt8((count >> 14) & 127), UInt8((count >> 7) & 127), UInt8(count & 127)])
        file.append(frame)
        file.append(Data(repeating: 0, count: 4_096))
        try file.write(to: url)
        let cachedAudio = await manager.cachedURLForBackgroundRead(for: song)
        XCTAssertNotNil(cachedAudio)
        let image = await CarPlayHomeContent.songArtwork(song, pixelSize: 100, sourceManager: manager)
        XCTAssertGreaterThan(pixel(try XCTUnwrap(image), x: 50, y: 50)[1], 240)
        let cachedArt = await MetadataAssetStore.shared.cachedCoverData(forSongID: song.id)
        XCTAssertNotNil(cachedArt, "Listing cached audio must populate the same cover cache as playback")
    }

    func testNowPlayingTrackSwitchAndRemoteSeekPreventStaleProgress() async throws {
        let player = AudioPlayerService(activateAudioSession: { _ in })
        let center = MPNowPlayingInfoCenter.default()
        let songA = Song(id: UUID().uuidString, title: "Outgoing", duration: 236, fileFormat: .flac, filePath: "a.flac", sourceID: "local")
        let songB = Song(id: UUID().uuidString, title: "Incoming", duration: 184, fileFormat: .flac, filePath: "b.flac", sourceID: "local")
        addTeardownBlock { @MainActor in player.currentSong = nil; player.clearNowPlayingInfo() }
        player.currentSong = songA; player.duration = 236; player.currentTime = 236
        player.updateNowPlayingInfo()
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyPlaybackDuration] as? TimeInterval, 236)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? TimeInterval, 236)
        player.currentSong = songB
        player.updateNowPlayingInfo()
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyPlaybackDuration] as? TimeInterval, 184)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? TimeInterval, 0)
        XCTAssertTrue(player.applyResolvedDuration(186.5, toSongID: songB.id))
        player.updateNowPlayingInfo()
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyPlaybackDuration] as? TimeInterval, 186.5)
        player.currentTime = 22; player.activeDecoderKind = .streaming
        center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] = 140.0
        XCTAssertEqual(player.handleRemoteChangePlaybackPositionCommand(140), .commandFailed)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? TimeInterval, 22)
    }

    private func render(_ view: some View, size: CGSize, name: String, scheme: ColorScheme = .light,
                        interact: ((UIView) async throws -> Void)? = nil) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = scheme == .light ? .light : .dark
        let host = UIHostingController(rootView: view.environment(\.locale, Locale(identifier: "zh-Hans")).preferredColorScheme(scheme))
        host.safeAreaRegions = []
        window.rootViewController = host
        window.frame = CGRect(origin: .zero, size: size)
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.frame = CGRect(origin: .zero, size: size)
        host.view.setNeedsLayout(); host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        try await interact?(host.view)
        host.view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { host.view.layer.render(in: $0.cgContext) }
        XCTAssertEqual(image.size, size)
        let attachment = XCTAttachment(image: image)
        attachment.name = name; attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
