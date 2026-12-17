import Foundation
import Testing
@testable import PrimuseKit

struct ServerListeningStatsTests {
    @Test func capabilityMatrixOnlyEnablesSourcesWithReliableReadEndpoints() {
        for type in [MusicSourceType.airsonic, .gonic, .zspace, .jellyfin, .emby, .songloft] {
            #expect(type.serverListeningStatsCapability == .aggregate)
        }
        for type in [MusicSourceType.subsonic, .navidrome, .plex] {
            #expect(type.serverListeningStatsCapability == .eventHistoryWithAggregateFallback)
        }

        for type in MusicSourceType.allCases where ![
            .subsonic, .navidrome, .airsonic, .gonic, .zspace, .jellyfin, .emby, .plex, .songloft,
        ].contains(type) {
            #expect(type.serverListeningStatsCapability == .unavailable)
        }
    }

    @Test func oldCachedPayloadsStillDecodeWithoutLifetimeCounter() throws {
        let data = Data(#"{"accountFingerprint":"old-account","temporalDetail":"aggregate","durationAvailability":"unavailable","tracks":[],"events":[]}"#.utf8)
        let payload = try JSONDecoder().decode(ServerListeningStatsPayload.self, from: data)
        #expect(payload.isStructurallyValid)
        #expect(payload.allTimePlayCount == nil)
    }

    @Test func actualDurationRequiresEveryEventToCarryServerDuration() {
        let invalid = ServerListeningStatsPayload(
            accountFingerprint: "future-service",
            temporalDetail: .events,
            durationAvailability: .actual,
            events: [
                .init(id: "a", remoteTrackID: "1", title: "One", playedAt: Date()),
            ]
        )
        #expect(!invalid.isStructurallyValid)
    }

    @Test func configurationFingerprintSeparatesSourcesAndIgnoresScanState() {
        let editedAt = Date(timeIntervalSince1970: 123)
        let base = MusicSource(
            id: "source-a",
            name: "Server",
            type: .navidrome,
            host: "music.example.com",
            username: "alice",
            lastScannedAt: Date(timeIntervalSince1970: 10),
            songCount: 10,
            modifiedAt: editedAt
        )
        var scanChanged = base
        scanChanged.lastScannedAt = Date(timeIntervalSince1970: 20)
        scanChanged.songCount = 99
        var accountChanged = base
        accountChanged.username = "bob"
        var sourceChanged = base
        sourceChanged.id = "source-b"

        #expect(ServerListeningStatsFingerprint.configuration(for: base)
            == ServerListeningStatsFingerprint.configuration(for: scanChanged))
        #expect(ServerListeningStatsFingerprint.configuration(for: base)
            != ServerListeningStatsFingerprint.configuration(for: accountChanged))
        #expect(ServerListeningStatsFingerprint.configuration(for: base)
            != ServerListeningStatsFingerprint.configuration(for: sourceChanged))
    }

    @Test func snapshotRejectsWrongConfigurationAndUnsupportedSource() {
        let source = MusicSource(
            id: "server",
            name: "Server",
            type: .jellyfin,
            host: "example.com",
            modifiedAt: Date(timeIntervalSince1970: 1)
        )
        let payload = ServerListeningStatsPayload(
            accountFingerprint: "account",
            temporalDetail: .aggregate
        )
        let snapshot = ServerListeningStatsSnapshot(
            sourceID: source.id,
            sourceType: source.type,
            configurationFingerprint: ServerListeningStatsFingerprint.configuration(for: source),
            fetchedAt: Date(),
            payload: payload
        )
        #expect(snapshot.isValid(for: source))

        var edited = source
        edited.username = "another"
        #expect(!snapshot.isValid(for: edited))

        let unsupported = MusicSource(id: "local", name: "Local", type: .local)
        let unsupportedSnapshot = ServerListeningStatsSnapshot(
            sourceID: unsupported.id,
            sourceType: unsupported.type,
            configurationFingerprint: ServerListeningStatsFingerprint.configuration(for: unsupported),
            fetchedAt: Date(),
            payload: payload
        )
        #expect(!unsupportedSnapshot.isValid(for: unsupported))
    }
}
