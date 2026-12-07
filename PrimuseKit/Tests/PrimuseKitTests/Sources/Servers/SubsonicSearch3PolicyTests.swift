import Foundation
import Testing
@testable import PrimuseKit

@Suite("Subsonic search3 compatibility policy and codecs")
struct SubsonicSearch3PolicyTests {
    private struct SampleRow: Decodable, Equatable, Sendable {
        let id: String
        let isVideo: Bool?

        enum CodingKeys: String, CodingKey { case id, isVideo }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try SubsonicFlexibleValue.requiredString(c, forKey: .id)
            isVideo = SubsonicFlexibleValue.optionalBool(c, forKey: .isVideo)
        }
    }

    @Test("StrictList decodes single-object and integer IDs, but throws on malformed rows to protect catalog scans")
    func strictListProtectsCatalogIntegrity() throws {
        let singleObject = Data(#"{"id": 42, "isVideo": "false"}"#.utf8)
        let decodedSingle = try JSONDecoder().decode(SubsonicStrictList<SampleRow>.self, from: singleObject)
        #expect(decodedSingle.values.count == 1)
        #expect(decodedSingle.values.first?.id == "42")
        #expect(decodedSingle.values.first?.isVideo == false)

        let corruptedArray = Data(#"[{"id": "ok-1"}, {"id": ""}]"#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(SubsonicStrictList<SampleRow>.self, from: corruptedArray)
        }
    }

    @Test("LossyList skips isolated malformed entries for realtime search and scraping")
    func lossyListIsolatesBadSearchEntries() throws {
        let mixedArray = Data(#"[{"id": 101, "isVideo": 0}, {"broken": true}, {"id": "track-2", "isVideo": "1"}]"#.utf8)
        let decoded = try JSONDecoder().decode(SubsonicLossyList<SampleRow>.self, from: mixedArray)
        #expect(decoded.values.map(\.id) == ["101", "track-2"])
        #expect(decoded.values.map(\.isVideo) == [false, true])
    }

    @Test("search2 fallback only triggers when search3 is unsupported, never on timeouts or auth errors")
    func search2FallbackPolicy() {
        #expect(SubsonicSearch3Policy.shouldFallbackToSearch2(
            isOpenSubsonic: false,
            serverType: "subsonic",
            httpStatusCode: 404
        ))
        #expect(SubsonicSearch3Policy.shouldFallbackToSearch2(
            isOpenSubsonic: false,
            serverType: nil,
            errorMessage: "Unknown method search3"
        ))
        #expect(!SubsonicSearch3Policy.shouldFallbackToSearch2(
            isOpenSubsonic: true,
            serverType: "navidrome",
            httpStatusCode: 503
        ))
        #expect(!SubsonicSearch3Policy.shouldFallbackToSearch2(
            isOpenSubsonic: false,
            serverType: "airsonic",
            httpStatusCode: 401
        ))
        #expect(!SubsonicSearch3Policy.shouldFallbackToSearch2(
            isOpenSubsonic: false,
            serverType: "airsonic",
            subsonicErrorCode: 40
        ))
        #expect(!SubsonicSearch3Policy.shouldFallbackToSearch2(
            isOpenSubsonic: true,
            serverType: "gonic"
        ))
    }

    @Test("Generic .subsonic source adopts multi-library scope once ping identifies Navidrome")
    func genericSubsonicRecognizesNavidromeCapabilities() {
        #expect(SubsonicSearch3Policy.organizesByServerLibrary(sourceType: .subsonic, serverType: "Navidrome"))
        #expect(SubsonicSearch3Policy.organizesByServerLibrary(sourceType: .navidrome, serverType: nil))
        #expect(!SubsonicSearch3Policy.organizesByServerLibrary(sourceType: .subsonic, serverType: "gonic"))
        #expect(SubsonicSearch3Policy.supportsWideAlbumSearch(isOpenSubsonic: true, serverType: "gonic"))
        #expect(SubsonicSearch3Policy.prefersFormPost(query: "a&b+c", supportsFormPost: true))
        #expect(!SubsonicSearch3Policy.prefersFormPost(query: "short", supportsFormPost: true))
    }

    @Test("Album deduplicator removes local source albums, title+artist matches, and duplicates")
    func albumDeduplication() {
        let hitA = ServerSearchAlbumHit(
            albumID: "alb-1", title: "Fantasy", artistName: "Jay Chou",
            sourceID: "s1", sourceName: "Navidrome", sourceType: .navidrome
        )
        let hitADup = ServerSearchAlbumHit(
            albumID: "alb-99", title: "fantasy", artistName: "jay chou",
            sourceID: "s2", sourceName: "OpenSubsonic", sourceType: .subsonic
        )
        let hitB = ServerSearchAlbumHit(
            albumID: "alb-2", title: "Octave", artistName: "Jay Chou",
            sourceID: "s1", sourceName: "Navidrome", sourceType: .navidrome
        )
        let hitLocal = ServerSearchAlbumHit(
            albumID: "alb-3", title: "Already Synced", artistName: "Artist",
            sourceID: "s1", sourceName: "Navidrome", sourceType: .navidrome
        )

        let filtered = ServerSearchResultDeduplicator.filterUnindexedAlbums(
            [hitLocal, hitA, hitADup, hitB],
            localSourceAlbumKeys: [ServerSearchResultDeduplicator.sourceAlbumKey(sourceID: "s1", albumID: "alb-3")],
            localTitleArtistKeys: [
                ServerSearchResultDeduplicator.normalizedAlbumTitleArtistKey(title: "Octave", artistName: "Jay Chou")!
            ]
        )
        #expect(filtered.map(\.albumID) == ["alb-1"])
    }

    @Test("Flexible scan status payload tolerates numeric lastScan, string count, and omitted scanning")
    func flexibleScanStatusDecodingAndEnvelopeCheck() throws {
        struct Envelope: Decodable {
            let scanStatus: SubsonicScanStatusPayload?
        }
        let pluginJSON = Data(#"{"scanStatus":{"count":"128","lastScan":1700000000000}}"#.utf8)
        let decoded = try JSONDecoder().decode(Envelope.self, from: pluginJSON)
        #expect(decoded.scanStatus?.scanning == false)
        #expect(decoded.scanStatus?.count == 128)
        #expect(decoded.scanStatus?.lastScan == "1700000000000")
        #expect(decoded.scanStatus?.error == nil)

        let dateParser = SubsonicCatalogDateParser()
        #expect(dateParser.date(from: "1700000000") == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(dateParser.date(from: "1700000000000") == Date(timeIntervalSince1970: 1_700_000_000))

        #expect(SubsonicEnvelopePresence.hasSubsonicEnvelope(Data(#"{"subsonic-response":{"status":"ok"}}"#.utf8)))
        #expect(!SubsonicEnvelopePresence.hasSubsonicEnvelope(Data(#"{"code":404,"msg":"not implemented"}"#.utf8)))
        #expect(!SubsonicEnvelopePresence.hasSubsonicEnvelope(Data("<html>404</html>".utf8)))
    }
}
