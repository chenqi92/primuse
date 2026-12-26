import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class MacWidgetPlaybackRateTests: XCTestCase {
    private func song(_ id: String) -> Song {
        Song(id: id, title: "Chapter 1", fileFormat: .m4a, filePath: "/\(id).m4a", sourceID: "fixture")
    }

    func testMacWidgetLyricsPublisherPropagatesPlaybackRateAndRepublishesOnSpeedChange() async {
        let center = NotificationCenter()
        var state = MacWidgetLyricsPublisher.State(
            song: song("book-1"),
            artist: "Narrator",
            position: 45,
            isPlaying: true,
            playbackRate: 1.5
        )
        var snapshots: [LyricsSnapshot?] = []
        let publisher = MacWidgetLyricsPublisher(
            state: { state },
            load: { _ in [LyricLine(id: "l1", timestamp: 0, text: "Opening line")] },
            enabled: { true },
            publish: { snapshots.append($0) },
            notificationCenter: center
        )
        defer { publisher.stop() }

        publisher.refresh()
        await publisher.waitForPendingPublication()
        XCTAssertEqual(snapshots.last??.playbackRate, 1.5)

        // Changing playback rate without changing song must republish with the new rate.
        state.playbackRate = 2.0
        publisher.refresh()
        await publisher.waitForPendingPublication()
        XCTAssertEqual(snapshots.compactMap { $0 }.map(\.playbackRate), [1.5, 2.0])
    }

    func testMacWidgetTimelineSignatureAndPublishRequestCarryPlaybackRate() {
        let request = MacWidgetPlaybackPublishRequest(
            currentSong: song("book-1"),
            artistDisplayName: "Narrator",
            isPlaying: true,
            sampledAt: Date(),
            currentTime: 60,
            duration: 600,
            queueSongIDs: [],
            playbackKind: .track,
            radioStationID: nil,
            repeatMode: .off,
            isLiked: false,
            spokenWord: nil,
            listeningSpace: .spokenWord,
            playbackRate: 1.75
        )
        XCTAssertEqual(request.playbackRate, 1.75)

        let oneX = PlaybackState(currentSongID: "book-1", isPlaying: true, currentTime: 60, duration: 600, playbackRate: 1.0)
        let fast = PlaybackState(currentSongID: "book-1", isPlaying: true, currentTime: 60, duration: 600, playbackRate: 1.75)
        XCTAssertNotEqual(
            AudioPlayerService.widgetTimelineSignature(for: oneX),
            AudioPlayerService.widgetTimelineSignature(for: fast)
        )
    }

    func testMacWidgetPlaybackClockRateHonorsLocalSpeedAndPinsLiveRadioToUnity() {
        let player = AudioPlayerService()
        let originalOutputMode = player.playbackSettings.outputMode
        let originalRate = player.playbackSettings.playbackRate
        defer {
            player.playbackSettings.outputMode = originalOutputMode
            player.playbackSettings.playbackRate = originalRate
        }
        player.playbackSettings.outputMode = .effects
        player.playbackSettings.playbackRate = 1.5

        player.playbackKind = .track
        player.isSystemAudioPlaybackActive = false
        XCTAssertEqual(player.widgetPlaybackClockRate, 1.5, accuracy: 0.001)

        player.isSystemAudioPlaybackActive = true
        XCTAssertEqual(player.widgetPlaybackClockRate, 1.0, accuracy: 0.001)

        player.isSystemAudioPlaybackActive = false
        player.playbackKind = .liveRadio
        XCTAssertEqual(player.widgetPlaybackClockRate, 1.0, accuracy: 0.001)
    }
}
