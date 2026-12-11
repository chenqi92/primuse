#if os(tvOS)
import XCTest
import PrimuseKit
@testable import PrimuseTV

@MainActor
final class TVRadioReconnectTests: XCTestCase {
    func testNetworkRecoveryAcceleratesBackoffAndStopsAfterSixFailedResolutions() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "TVRadioReconnect." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = TVStore(sourcesStore: SourcesStore(storageDirectoryURL: directory),
                            library: MusicLibrary(storageDirectory: directory), defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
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
