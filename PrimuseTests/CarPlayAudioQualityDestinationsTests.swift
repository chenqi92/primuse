#if os(iOS)
@preconcurrency import CarPlay
import Foundation
import enum MusicKit.AudioVariant
import PrimuseKit
import UIKit
import XCTest
@testable import Primuse

/// 点车机正在播放页的音频信息:有专辑、有艺人时多出「前往专辑」「前往艺人」。码率键照旧放得下就仍是弹窗,
/// 放不下(能切码率的源)就推一页列表,码率各档和去处都在。车机弹窗只给一个键时,能切码率的源没有去处也推列表。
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
        let popup = delegate.audioQualityPopupTemplate(for: song, player: player)
        XCTAssertEqual(popup.titleVariants, ["Apple Music"])
        let variants: [(MusicKit.AudioVariant?, String, String?)] = [
            (.lossless, "waveform", AudioQuality.lossless.displayName),
            (.highResolutionLossless, "waveform.circle.fill", "Hi-Res"),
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
            let expected = try XCTUnwrap(UIImage(systemName: symbol)?.pngData(), symbol)
            for action in [CarPlayNowPlayingAction.audioBadge, .audioQuality] {
                let button = try XCTUnwrap(delegate.makeNowPlayingButton(action, quality: quality) as? CPNowPlayingImageButton)
                XCTAssertEqual(button.image?.pngData(), expected, symbol)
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

    func testLocalSongOffersDestinationsBesideOKInTheAlert() throws {
        let suite = "CarPlayAudioQualityDestinations.local.\(UUID().uuidString)"
        let (player, defaults) = try makePlayer(suite)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let sources = SourcesStore(storageDirectoryURL: directory)
        let song = Song(id: "carplay-destinations-local", title: "晨间公路", artistName: "纸船乐队",
                        fileFormat: .flac, filePath: "fixture.flac", sourceID: "fixture",
                        bitRate: 1_411, sampleRate: 44_100, bitDepth: 16)
        player.currentSong = song
        let delegate = CarPlaySceneDelegate()

        let presentation = delegate.audioQualityPopupPresentation(
            for: song, sourcesStore: sources, sourceManager: AppServices.shared.sourceManager,
            player: player, maximumActionCount: 3, navigation: both
        )
        XCTAssertEqual(presentation.layout, .alert)
        XCTAssertEqual(presentation.actions.map(\.title), [
            String(localized: "go_to_album"), String(localized: "go_to_artist"), String(localized: "carplay_ok"),
        ])
        let alert = try XCTUnwrap(delegate.audioQualityTemplate(
            for: song, sourcesStore: sources, player: player, maximumActionCount: 3, navigation: both
        ) as? CPAlertTemplate)
        XCTAssertEqual(alert.userInfo as? CarPlaySceneDelegate.AudioQualityPopupContext, .init(songID: song.id))
        XCTAssertTrue(alert.titleVariants.contains { $0.contains("FLAC") })

        // 只有艺人:只多「前往艺人」。
        let artistOnly = delegate.audioQualityPopupPresentation(
            for: song, sourcesStore: sources, sourceManager: AppServices.shared.sourceManager, player: player,
            maximumActionCount: 3, navigation: .init(hasAlbum: false, hasArtist: true)
        )
        XCTAssertEqual(artistOnly.actions.map(\.kind), [.goToArtist, .dismiss])
        // 记下这台模拟器上弹窗允许几个键(车上各车型不同,决定弹窗还是列表)。
        print("CarPlay CPAlertTemplate.maximumActionCount = \(CPAlertTemplate.maximumActionCount)")
    }

    func testSwitchableSourceMovesToAListWithEveryBitrateAndBothDestinations() throws {
        let suite = "CarPlayAudioQualityDestinations.switching.\(UUID().uuidString)"
        let (player, defaults) = try makePlayer(suite)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let sources = SourcesStore(storageDirectoryURL: directory)
        let navidrome = MusicSource(id: "navidrome-destinations-test", name: "Navidrome", type: .navidrome,
                                    host: "music.example.com", port: 443, useSsl: true, username: "tester")
        sources.add(navidrome)
        let song = Song(id: "carplay-destinations-navidrome", title: "Lossless Track", duration: 240,
                        fileFormat: .flac, filePath: "/songs/42.flac", sourceID: navidrome.id,
                        bitRate: 1_411, sampleRate: 44_100, bitDepth: 16)
        player.currentSong = song
        player.activeTranscodePlan = .transcode(bitRateKbps: 320, format: .mp3)
        let delegate = CarPlaySceneDelegate()

        let list = try XCTUnwrap(delegate.audioQualityTemplate(
            for: song, sourcesStore: sources, player: player, maximumActionCount: 3, navigation: both
        ) as? CPListTemplate)
        XCTAssertEqual(list.userInfo as? CarPlaySceneDelegate.AudioQualityPopupContext, .init(songID: song.id))
        let texts = list.sections.map { $0.items.compactMap { ($0 as? CPListItem)?.text } }
        XCTAssertEqual(texts.count, 3)
        XCTAssertTrue(texts.first?.first?.contains("MP3") == true, "the first row carries the specs: \(texts)")
        XCTAssertEqual(texts.dropFirst().first, StreamQualityPreference.allCases.map { preference in
            preference == .kbps320 ? "✓ \(preference.displayName)" : preference.displayName
        })
        XCTAssertEqual(texts.last, [String(localized: "go_to_album"), String(localized: "go_to_artist")])

        // 没有去处:还是原来的码率弹窗,三个键。
        let plain = delegate.audioQualityPopupPresentation(
            for: song, sourcesStore: sources, sourceManager: AppServices.shared.sourceManager,
            player: player, maximumActionCount: 3
        )
        XCTAssertEqual(plain.layout, .alert)
        XCTAssertEqual(plain.actions.map(\.title), [
            StreamQualityPreference.original.displayName,
            "✓ \(StreamQualityPreference.kbps320.displayName)",
            StreamQualityPreference.kbps128.displayName,
        ])
        XCTAssertTrue(delegate.audioQualityTemplate(
            for: song, sourcesStore: sources, player: player, maximumActionCount: 3, navigation: .none
        ) is CPAlertTemplate)

        // 车机弹窗只给一个键(测试宿主里就是这样):没有去处也推列表,码率各档都能选。
        let oneKey = try XCTUnwrap(delegate.audioQualityTemplate(
            for: song, sourcesStore: sources, player: player, maximumActionCount: 1, navigation: .none
        ) as? CPListTemplate)
        let oneKeyTexts = oneKey.sections.map { $0.items.compactMap { ($0 as? CPListItem)?.text } }
        XCTAssertEqual(oneKeyTexts.count, 2)
        XCTAssertEqual(oneKeyTexts.last, texts.dropFirst().first)
    }
}
#endif
