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

    @Test("A star is a time; a flag counts as written, and an empty text or year 1 means no star")
    func starredFlag() throws {
        struct Row: Decodable {
            enum CodingKeys: CodingKey { case starred }
            let isStarred: Bool

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                isStarred = SubsonicFlexibleValue.isStarred(fields, forKey: .starred)
            }
        }
        func read(_ rows: String) throws -> [Bool] {
            try JSONDecoder().decode([Row].self, from: Data(rows.utf8)).map(\.isStarred)
        }
        #expect(try read(#"[{"starred":"2026-01-01T00:00:00Z"},{"starred":true},{"starred":1767225600000}]"#) == [true, true, true])
        #expect(try read(#"[{},{"starred":null},{"starred":""},{"starred":false}]"#) == [false, false, false, false])
        #expect(try read(#"[{"starred":"0001-01-01T00:00:00Z"}]"#) == [false])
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
            albumID: "alb-1", title: "Sample Days", artistName: "Sean Tester",
            sourceID: "s1", sourceName: "Navidrome", sourceType: .navidrome
        )
        let hitADup = ServerSearchAlbumHit(
            albumID: "alb-99", title: "sample days", artistName: "sean tester",
            sourceID: "s2", sourceName: "OpenSubsonic", sourceType: .subsonic
        )
        let hitB = ServerSearchAlbumHit(
            albumID: "alb-2", title: "First Sample", artistName: "Sean Tester",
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
                ServerSearchResultDeduplicator.normalizedAlbumTitleArtistKey(title: "First Sample", artistName: "Sean Tester")!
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

    @Test("Realtime payload normalizer handles bridge XML envelopes, string-array artists, plural keys, and slash song IDs")
    func realtimePayloadNormalizerAndSlashSongIDs() throws {
        let xmlSearch = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <subsonic-response xmlns="http://subsonic.org/restapi" status="ok" version="1.16.1">
          <searchResult3>
            <album id="netease/alb-1" name="某张专辑" artist="陈试声" songCount="11" year="2003"/>
            <song id="netease/1974443814" title="某首歌" album="某张专辑" artist="陈试声" duration="269" suffix="flac" isDir="false"/>
          </searchResult3>
        </subsonic-response>
        """.utf8)
        let normalizedXML = SubsonicRealtimePayloadNormalizer.normalizeData(xmlSearch)
        let xmlObj = try JSONSerialization.jsonObject(with: normalizedXML) as? [String: Any]
        let xmlResp = xmlObj?["subsonic-response"] as? [String: Any]
        let xmlResult3 = xmlResp?["searchResult3"] as? [String: Any]
        #expect(xmlResp?["status"] as? String == "ok")
        #expect((xmlResult3?["album"] as? [[String: Any]])?.first?["id"] as? String == "netease/alb-1")
        #expect((xmlResult3?["song"] as? [[String: Any]])?.first?["id"] as? String == "netease/1974443814")

        let quirkyJSON = Data("""
        {
          "subsonic-response": {
            "status": "ok",
            "searchResult3": {
              "albums": [{"id": 77, "name": 2031, "artists": ["Nora Sample"], "created": 1715000000}],
              "songs": [{"id": "qq/99.1", "title": 2031, "artists": ["Nora Sample"], "duration": 231.8, "created": 1715000000}]
            }
          }
        }
        """.utf8)
        let normalizedJSON = SubsonicRealtimePayloadNormalizer.normalizeData(quirkyJSON)
        let jsonObj = try JSONSerialization.jsonObject(with: normalizedJSON) as? [String: Any]
        let jsonResp = jsonObj?["subsonic-response"] as? [String: Any]
        let result3 = jsonResp?["searchResult3"] as? [String: Any]
        let firstSong = (result3?["song"] as? [[String: Any]])?.first
        #expect(firstSong?["title"] as? String == "2031")
        #expect(firstSong?["created"] as? String == "1715000000")
        let normalizedArtists = firstSong?["artists"] as? [[String: Any]]
        #expect(normalizedArtists?.first?["name"] as? String == "Nora Sample")

        struct FloatHolder: Decodable {
            let duration: Int?
            let size: Int64?
            enum CodingKeys: String, CodingKey { case duration, size }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                duration = SubsonicFlexibleValue.optionalInt(c, forKey: .duration)
                size = SubsonicFlexibleValue.optionalInt64(c, forKey: .size)
            }
        }
        let floatDecoded = try JSONDecoder().decode(FloatHolder.self, from: Data(#"{"duration":231.8,"size":1048576.0}"#.utf8))
        #expect(floatDecoded.duration == 232)
        #expect(floatDecoded.size == 1_048_576)
        // 无符号的 -1、超大指数：当作没有这个字段，不能触发整数转换陷阱。
        for raw in ["18446744073709551615", "\"18446744073709551615\"", "1e30", "\"1e30\"", "\"nan\"", "-1e19"] {
            let huge = try JSONDecoder().decode(FloatHolder.self, from: Data("{\"duration\":\(raw),\"size\":\(raw)}".utf8))
            #expect(huge.duration == nil, "\(raw)")
            #expect(huge.size == nil, "\(raw)")
        }

        #expect(SubsonicStreamResolver.songID(from: "/songs/netease/1974443814.flac") == "netease/1974443814")
        #expect(SubsonicStreamResolver.songID(from: "/songs/qq:0039MnYb.v1.mp3") == "qq:0039MnYb.v1")
    }
}
