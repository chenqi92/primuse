#if os(tvOS)
import AVFoundation
import XCTest
import PrimuseKit
@testable import PrimuseTV

@MainActor
final class TVRadioReconnectTests: XCTestCase {
    private func field(_ identifier: AVMetadataIdentifier, _ value: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = value as NSString
        item.dataType = kCMMetadataBaseDataType_UTF8 as String
        return item.copy() as! AVMetadataItem
    }

    func testTimedMetadataRecognizesICYAndSeparateID3Fields() async throws {
        let icy = try XCTUnwrap(TVRadioMetadataGroup(items: [
            field(.icyMetadataStreamTitle, "StreamTitle='North Pier - First Light';StreamUrl='https://example.org/';\0"),
            field(.commonIdentifierTitle, "Station name"),
        ]))
        let icyTitle = await icy.displayTitle()
        XCTAssertEqual(icyTitle, "North Pier - First Light")
        let reversed = try XCTUnwrap(TVRadioMetadataGroup(items: [
            field(.icyMetadataStreamTitle, "StreamUrl='https://example.org/';StreamTitle='Night Signals';"),
        ]))
        let reversedTitle = await reversed.displayTitle()
        XCTAssertEqual(reversedTitle, "Night Signals")
        let id3 = try XCTUnwrap(TVRadioMetadataGroup(items: [
            field(.id3MetadataTitleDescription, "Second Light"),
            field(.id3MetadataLeadPerformer, "North    Pier"),
        ]))
        let id3Title = await id3.displayTitle()
        XCTAssertEqual(id3Title, "North Pier - Second Light")
        let combined = try XCTUnwrap(TVRadioMetadataGroup(items: [
            field(.commonIdentifierArtist, "North Pier"),
            field(.commonIdentifierTitle, "North Pier – First Light"),
        ]))
        let combinedTitle = await combined.displayTitle()
        XCTAssertEqual(combinedTitle, "North Pier – First Light")
        XCTAssertNil(TVRadioMetadataGroup(items: [field(.icyMetadataStreamURL, "https://example.org/")]))
        let empty = try XCTUnwrap(TVRadioMetadataGroup(items: [field(.icyMetadataStreamTitle, " \n\0")]))
        let emptyTitle = await empty.displayTitle()
        XCTAssertNil(emptyTitle)
    }

    private func makeStore() throws -> TVStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "TVRadioMetadata." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        return TVStore(sourcesStore: SourcesStore(storageDirectoryURL: directory),
                       library: MusicLibrary(storageDirectory: directory), defaults: defaults,
                       sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
    }

    func testOnlyThePlayingStationAndMiniPlayerFollowTheLatestTimedGroup() async throws {
        let store = try makeStore()
        let station = RadioStation(id: "north", name: "North", streamURL: "https://example.org/north")
        let other = RadioStation(id: "south", name: "South", streamURL: "https://example.org/south")
        store.currentRadioStationID = station.id
        store.isLiveRadio = true
        store.nowPlaying.title = station.name
        XCTAssertEqual(store.radioSubtitle(for: station), station.tvPlaybackSubtitle)
        XCTAssertNil(store.liveRadioTrack)

        let updated = expectation(description: "latest valid track delivered")
        let receiver = TVLiveMetadataReceiver { title in
            store.engine.onLiveMetadata?(title)
            updated.fulfill()
        }
        let groups = [
            [field(.commonIdentifierArtist, "Old Artist"), field(.commonIdentifierTitle, "Old Title")],
            [field(.icyMetadataStreamTitle, "  Night   Signals  ")],
            [field(.icyMetadataStreamTitle, "  ")],
            [field(.commonIdentifierArtist, "Another Artist")],
        ].map { AVTimedMetadataGroup(items: $0, timeRange: .zero) }
        receiver.metadataOutput(AVPlayerItemMetadataOutput(identifiers: nil),
                                didOutputTimedMetadataGroups: groups, from: nil)
        await fulfillment(of: [updated], timeout: 3)
        withExtendedLifetime(receiver) {
            XCTAssertEqual(store.nowPlaying.title, station.name)
            XCTAssertEqual(store.nowPlaying.artist, "Night Signals")
            XCTAssertEqual(store.miniPlayerSubtitle, "Night Signals")
            XCTAssertEqual(store.radioSubtitle(for: station), "Night Signals")
            XCTAssertEqual(store.radioSubtitle(for: other), other.tvPlaybackSubtitle)
            store.isLiveRadio = false
            store.nowPlaying.artist = "Local Artist"
            XCTAssertEqual(store.miniPlayerSubtitle, "Local Artist")
            XCTAssertEqual(store.radioSubtitle(for: station), station.tvPlaybackSubtitle)
        }
    }

    func testNetworkRecoveryAcceleratesBackoffAndStopsAfterSixFailedResolutions() async throws {
        let store = try makeStore()
        let station = RadioStation(id: "unresolved", name: "Test station", streamURL: "")
        store.radioStations = [station]
        store.currentRadioStationID = station.id
        store.isLiveRadio = true
        store.activePlaybackRequestID = UUID()
        defer { store.cancelRadioReconnect() }

        store.engine.onFailure?("Stream failed")
        for attempt in 1...6 {
            XCTAssertNotNil(store.radioReconnectTask)
            XCTAssertFalse(store.handleRadioNetworkRecoveryIfNeeded(isNetworkReachable: false))
            XCTAssertTrue(store.handleRadioNetworkRecoveryIfNeeded(isNetworkReachable: true))
            let retry = try XCTUnwrap(store.radioReconnectTask)
            await retry.value
            XCTAssertEqual(store.radioReconnectAttempt, attempt)
        }
        XCTAssertNotNil(store.playbackIssue)
        XCTAssertNil(store.radioReconnectTask)
        store.engine.onFailure?("Stream failed again")
        XCTAssertNil(store.radioReconnectTask)
        XCTAssertFalse(store.handleRadioNetworkRecoveryIfNeeded(isNetworkReachable: true))
    }
}
#endif
