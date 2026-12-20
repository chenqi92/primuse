#if os(iOS)
@preconcurrency import CarPlay
import Foundation
import enum MusicKit.AudioVariant
import PrimuseKit
import UIKit
import XCTest
@testable import Primuse

@MainActor
final class CarPlayAudioQualityDestinationsTests: XCTestCase {
    private let both = CarPlayAudioQualityPopupPolicy.Navigation(hasAlbum: true, hasArtist: true)

    private func makePlayer(_ suite: String) throws -> (AudioPlayerService, UserDefaults) {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.wifiStreamQuality = .kbps320
        settings.cellularStreamQuality = .kbps320
        return (AudioPlayerService(playbackSettings: settings, activateAudioSession: { _ in }), defaults)
    }

    func testAppleMusicButtonsFollowTheActiveVariantEvenWhenTheCatalogOffersHiRes() throws {
        let suite = "CarPlayAudioQuality.variant.\(UUID().uuidString)"
        let (player, defaults) = try makePlayer(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let song = Song(id: "am", title: "听潮", fileFormat: .alac, filePath: "catalog-id",
                        sourceID: AppleMusicLibraryIdentity.sourceID, audioVariants: [.highResolutionLossless])
        let request = UUID()
        player.currentSong = song
        player.activeAppleMusicRequestID = request
        let delegate = CarPlaySceneDelegate()
        player.audioEngine.refreshObservedOutputSampleRate()
        let popup = delegate.audioQualityPopupPresentation(for: song, player: player)
        XCTAssertEqual(popup.titleVariants, ["Apple Music"])
        let variants: [(MusicKit.AudioVariant?, String?, String?)] = [
            (.lossless, "waveform", AudioQuality.lossless.displayName),
            (.highResolutionLossless, nil, "Hi-Res"),
            (.lossyStereo, "waveform.path", PMString("audio_variant_lossy_stereo")),
            (.dolbyAtmos, "person.wave.2.fill", PMString("audio_variant_dolby_atmos")),
            (.dolbyAudio, "person.wave.2.fill", PMString("audio_variant_dolby_audio")),
            (.spatialAudio, "person.wave.2.fill", String(localized: "spatial_audio")),
            (nil, "waveform.badge.magnifyingglass", nil)
        ]
        for (variant, symbol, title) in variants {
            let playback = variant.map {
                AppleMusicService.PlaybackAudio(requestID: request, queueEntryID: nil, itemID: song.filePath, variant: $0)
            }
            let quality = player.carPlayAudioQuality(for: song, playback: playback)
            XCTAssertEqual(quality.topRightTitle(style: .badgeAndSpecs), title ?? "")
            for action in [CarPlayNowPlayingAction.audioBadge, .audioQuality] {
                let button = try XCTUnwrap(delegate.makeNowPlayingButton(action, quality: quality) as? CPNowPlayingImageButton)
                let image = try XCTUnwrap(button.image)
                if let symbol {
                    XCTAssertEqual(image.pngData(), try XCTUnwrap(UIImage(systemName: symbol)?.pngData()), symbol)
                } else {
                    let expected = CarPlaySceneDelegate.audioQualityButtonImage(["Hi-", "Res"], scale: delegate.artworkScale)
                    XCTAssertEqual(try XCTUnwrap(image.cgImage?.dataProvider?.data) as Data,
                                   try XCTUnwrap(expected.cgImage?.dataProvider?.data) as Data)
                }
                XCTAssertEqual(button.accessibilityLabel, title.map { "Apple Music · \($0)" } ?? "Apple Music")
            }
        }
    }

    func testAppleMusicBadgeStaysWithItsPlaybackRequestAndQueueOccurrence() throws {
        let suite = "CarPlayAudioQuality.occurrence.\(UUID().uuidString)"
        let (player, defaults) = try makePlayer(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let song = Song(id: "am", title: "初晴", fileFormat: .aac, filePath: "library-id",
                        sourceID: AppleMusicLibraryIdentity.sourceID)
        let request = UUID()
        player.currentSong = song
        player.activeAppleMusicRequestID = request
        let entry = QueueEntry(song: song)
        let playback = AppleMusicService.PlaybackAudio(
            requestID: request, queueEntryID: entry.id, itemID: "catalog-id", variant: .highResolutionLossless
        )
        func title() -> String? { player.carPlayAudioQuality(for: song, playback: playback).tierLabel }
        XCTAssertNil(title())
        player.queueEntries = [entry, QueueEntry(song: song)]
        player.isPrimuseManagingAppleMusicQueue = true
        XCTAssertEqual(title(), "Hi-Res")
        player.currentIndex = 1
        XCTAssertNil(title())
        player.currentIndex = 0
        player.activeAppleMusicRequestID = UUID()
        XCTAssertNil(title())
        player.activeAppleMusicRequestID = request
        player.appleMusicImportedFilePlaybackSongID = song.id
        XCTAssertNil(title())
    }

    @MainActor
    private final class Controller: CarPlayAudioQualityPresenting {
        var presentedTemplate: CPTemplate?
        var connected = true
        var onPresent: (() -> Void)?
        var onDismiss: (() -> Void)?
        var rejectDismissal = false
        var dismissAttempts = 0
        var refreshCount = 0
        var destinations: [Bool] = []

        func presentTemplate(_ template: CPTemplate, animated: Bool) async throws -> Bool {
            XCTAssertNil(presentedTemplate)
            XCTAssertTrue(template is CPAlertTemplate || template is CPActionSheetTemplate)
            onPresent?()
            presentedTemplate = template
            return true
        }

        func dismissTemplate(animated: Bool) async throws -> Bool {
            XCTAssertNotNil(presentedTemplate)
            dismissAttempts += 1
            if rejectDismissal { return false }
            presentedTemplate = nil
            onDismiss?()
            return true
        }

        func popup(for song: Song, player: AudioPlayerService) -> CarPlaySceneDelegate.AudioQualityPopup {
            .init(songID: song.id, player: player,
                  controller: { [weak self] in self?.connected == true ? self : nil },
                  refreshButtons: { [weak self] in self?.refreshCount += 1 },
                  openDestination: { [weak self] artistsOnly in
                      XCTAssertNil(self?.presentedTemplate)
                      self?.destinations.append(artistsOnly)
                  })
        }

        var actions: [CPAlertAction] {
            (presentedTemplate as? CPActionSheetTemplate)?.actions ?? (presentedTemplate as? CPAlertTemplate)?.actions ?? []
        }

        func tap(_ title: String) async throws {
            let button = try XCTUnwrap(actions.first { $0.title == title }, "Missing \(title) in \(actions.map(\.title))")
            let previous = dismissAttempts
            button.handler(button)
            for _ in 0..<100 {
                if dismissAttempts > previous { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("Did not dismiss \(title)")
        }
    }

    func testLocalSongShowsDestinationsInPlaceAndOnlyNavigatesOnSelection() async throws {
        let suite = "CarPlayAudioQualityDestinations.local.\(UUID().uuidString)"
        let (player, defaults) = try makePlayer(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let song = Song(id: suite, title: "晨间公路", artistName: "纸船乐队",
                        fileFormat: .flac, filePath: "fixture.flac", sourceID: suite,
                        bitRate: 1_411, sampleRate: 44_100, bitDepth: 16)
        player.currentSong = song
        let delegate = CarPlaySceneDelegate()
        let controller = Controller()
        let popup = controller.popup(for: song, player: player)
        let plain = delegate.audioQualityPopupPresentation(for: song, player: player)
        await popup.present(plain)
        let alert = try XCTUnwrap(controller.presentedTemplate as? CPAlertTemplate)
        XCTAssertTrue(alert.titleVariants.contains { $0.contains("FLAC") })
        try await controller.tap(String(localized: "carplay_ok"))
        XCTAssertNil(controller.presentedTemplate)

        let menu = delegate.audioQualityPopupPresentation(for: song, player: player, maximumActionCount: 1, navigation: both)
        await popup.present(menu)
        let sheet = try XCTUnwrap(controller.presentedTemplate as? CPActionSheetTemplate)
        XCTAssertTrue(sheet.title?.contains("FLAC") == true)
        XCTAssertEqual(sheet.actions.map(\.title), [
            String(localized: "go_to_album"), String(localized: "go_to_artist"), String(localized: "carplay_ok")
        ])
        XCTAssertEqual(sheet.actions.last?.style, .cancel)
        XCTAssertTrue(controller.destinations.isEmpty)
        try await controller.tap(String(localized: "go_to_album"))
        XCTAssertNil(controller.presentedTemplate)
        XCTAssertEqual(controller.destinations, [false])

        let artistOnly = delegate.audioQualityPopupPresentation(
            for: song, player: player, navigation: .init(hasAlbum: false, hasArtist: true)
        )
        await popup.present(artistOnly)
        XCTAssertEqual(controller.actions.map(\.title), [String(localized: "go_to_artist"), String(localized: "carplay_ok")])
        try await controller.tap(String(localized: "go_to_artist"))
        XCTAssertEqual(controller.destinations, [false, true])
    }

    private func streamingFixture() throws -> (Song, SourcesStore, AudioPlayerService) {
        let suite = "CarPlayAudioQualityDestinations.switching.\(UUID().uuidString)"
        let (player, defaults) = try makePlayer(suite)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { @MainActor in
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let sources = SourcesStore(storageDirectoryURL: directory)
        let navidrome = MusicSource(id: suite, name: "Navidrome", type: .navidrome,
                                    host: "music.example.com", port: 443, useSsl: true, username: "tester")
        sources.add(navidrome)
        let song = Song(id: "carplay-destinations-navidrome", title: "Lossless Track", duration: 240,
                        fileFormat: .flac, filePath: "/songs/42.flac", sourceID: navidrome.id,
                        bitRate: 1_411, sampleRate: 44_100, bitDepth: 16)
        player.currentSong = song
        player.activeTranscodePlan = .transcode(bitRateKbps: 320, format: .mp3)
        return (song, sources, player)
    }

    func testStreamingSheetReplacesEachLevelBeforeChangingQualityOrOpeningAnArtist() async throws {
        let (song, sources, player) = try streamingFixture()
        let controller = Controller()
        let popup = controller.popup(for: song, player: player)
        let delegate = CarPlaySceneDelegate()
        let menu = delegate.audioQualityPopupPresentation(
            for: song, sourcesStore: sources, player: player, maximumActionCount: 1, navigation: both
        )
        await popup.present(menu)
        let sheet = try XCTUnwrap(controller.presentedTemplate as? CPActionSheetTemplate)
        XCTAssertTrue(sheet.title?.contains("MP3") == true)
        XCTAssertTrue(sheet.message?.contains("FLAC") == true)
        XCTAssertEqual(sheet.actions.last?.style, .cancel)
        XCTAssertEqual(sheet.actions.count, 3)
        let destinationGroup = try XCTUnwrap(sheet.actions.dropFirst().first?.title)
        try await controller.tap(destinationGroup)
        XCTAssertTrue(controller.destinations.isEmpty)
        try await controller.tap(String(localized: "go_to_artist"))
        XCTAssertEqual(controller.destinations, [true])

        await popup.present(menu)
        try await controller.tap(String(localized: "streaming_quality_section"))
        let current = "✓ " + StreamQualityPreference.kbps320.displayName
        XCTAssertEqual(controller.actions.last?.title, current)
        try await controller.tap(current)
        XCTAssertNil(controller.presentedTemplate)
        XCTAssertEqual(controller.refreshCount, 0)

        let ratesOnly = delegate.audioQualityPopupPresentation(
            for: song, sourcesStore: sources, player: player, maximumActionCount: 1
        )
        await popup.present(ratesOnly)
        let target = StreamQualityPreference.kbps192.displayName
        let pair = try XCTUnwrap(controller.actions.first { $0.title.contains(target) })
        try await controller.tap(pair.title)
        try await controller.tap(String(localized: "cancel"))
        XCTAssertEqual(player.activeStreamQualityPreference, .kbps320)
        XCTAssertNil(controller.presentedTemplate)

        await popup.present(menu)
        try await controller.tap(String(localized: "streaming_quality_section"))
        try await controller.tap(pair.title)
        try await controller.tap(target)
        XCTAssertNil(controller.presentedTemplate)
        XCTAssertEqual(player.activeStreamQualityPreference, .kbps192)
        XCTAssertEqual(controller.refreshCount, 1)
        XCTAssertEqual(controller.destinations, [true])
    }

    func testTrackChangeAndDisconnectDuringDismissalSuppressFollowupActions() async throws {
        let (song, sources, player) = try streamingFixture()
        let controller = Controller()
        let popup = controller.popup(for: song, player: player)
        let menu = CarPlaySceneDelegate().audioQualityPopupPresentation(
            for: song, sourcesStore: sources, player: player, maximumActionCount: 1, navigation: both
        )
        await popup.present(menu)
        let context = try XCTUnwrap(controller.presentedTemplate?.userInfo as? CarPlaySceneDelegate.AudioQualityPopupContext)
        controller.onDismiss = { player.currentSong = nil }
        try await controller.tap(String(localized: "streaming_quality_section"))
        XCTAssertFalse(context.isCurrent(for: player))
        XCTAssertNil(controller.presentedTemplate)
        player.currentSong = song
        controller.onDismiss = nil
        await popup.present(menu)
        try await controller.tap(String(localized: "streaming_quality_section"))
        let target = StreamQualityPreference.original.displayName
        let pair = try XCTUnwrap(controller.actions.first { $0.title.contains(target) })
        try await controller.tap(pair.title)
        controller.onDismiss = { [weak controller] in controller?.connected = false }
        try await controller.tap(target)
        XCTAssertNil(controller.presentedTemplate)
        XCTAssertEqual(player.activeStreamQualityPreference, .kbps320)
        XCTAssertTrue(controller.destinations.isEmpty)
    }

    func testDismissalRejectionCanBeRetriedAndLatePresentationClosesAfterTrackChange() async throws {
        let (song, sources, player) = try streamingFixture()
        let controller = Controller()
        let popup = controller.popup(for: song, player: player)
        let menu = CarPlaySceneDelegate().audioQualityPopupPresentation(
            for: song, sourcesStore: sources, player: player, maximumActionCount: 1,
            navigation: .init(hasAlbum: true, hasArtist: false)
        )
        await popup.present(menu)
        let original = try XCTUnwrap(controller.presentedTemplate)
        controller.rejectDismissal = true
        try await controller.tap(String(localized: "go_to_album"))
        XCTAssertTrue(controller.presentedTemplate === original)
        XCTAssertTrue(controller.destinations.isEmpty)
        controller.rejectDismissal = false
        try await controller.tap(String(localized: "go_to_album"))
        XCTAssertNil(controller.presentedTemplate)
        XCTAssertEqual(controller.destinations, [false])

        controller.onPresent = { player.currentSong = nil }
        await popup.present(menu)
        XCTAssertNil(controller.presentedTemplate)
        XCTAssertEqual(controller.destinations, [false])
    }
}
#endif
