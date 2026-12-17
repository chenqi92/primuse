import CryptoKit
import Foundation
import Testing
@testable import PrimuseKit

@Suite("ServerNowPlayingParser")
struct ServerNowPlayingParserTests {
    @Test("Parses multi-user array and sorts by minutesAgo ascending")
    func multiUserArrayAndSorting() throws {
        let data = Data("""
        {
          "subsonic-response": {
            "status": "ok",
            "version": "1.16.1",
            "type": "navidrome",
            "nowPlaying": {
              "entry": [
                {
                  "id": "track-2",
                  "title": "First Sample",
                  "artist": "Kieran Vale",
                  "album": "Sample Days",
                  "duration": 562,
                  "suffix": "FLAC",
                  "bitRate": 960,
                  "path": "Kieran Vale/Sample Days/01 First Sample.flac",
                  "username": "bob",
                  "minutesAgo": 12,
                  "playerId": 2,
                  "playerName": "Web UI"
                },
                {
                  "id": "track-1",
                  "title": "Second Sample",
                  "displayArtist": "Ollie Brasswick",
                  "artist": "[Unknown Artist]",
                  "album": "Second Sample",
                  "duration": 642,
                  "suffix": "mp3",
                  "bitRate": 320,
                  "username": "alice",
                  "minutesAgo": 0,
                  "playerId": 1,
                  "playerName": "Primuse iOS"
                },
                {
                  "id": "track-3",
                  "title": "Paper Leaves",
                  "artist": "Bram Keyworth",
                  "username": "carol",
                  "minutesAgo": 3,
                  "playerName": "Primuse Mac"
                }
              ]
            }
          }
        }
        """.utf8)

        let entries = try ServerNowPlayingParser.parse(data: data)
        #expect(entries.count == 3)
        #expect(entries.map(\.username) == ["alice", "carol", "bob"])
        #expect(entries.map(\.minutesAgo) == [0, 3, 12])

        #expect(entries[0].songID == "track-1")
        #expect(entries[0].title == "Second Sample")
        #expect(entries[0].artist == "Ollie Brasswick")
        #expect(entries[0].album == "Second Sample")
        #expect(entries[0].playerName == "Primuse iOS")
        #expect(entries[0].duration == 642)
        #expect(entries[0].suffix == "mp3")
        #expect(entries[0].bitRate == 320)
        #expect(entries[0].subtitleText == "Ollie Brasswick · Second Sample")
        #expect(entries[0].formatBadgeText == "MP3 · 320 kbps")

        #expect(entries[2].suffix == "flac")
        #expect(entries[2].serverPath == "Kieran Vale/Sample Days/01 First Sample.flac")
        #expect(entries[2].formatBadgeText == "FLAC · 960 kbps")
    }

    @Test("Parses single-user dictionary entry and disambiguates duplicate IDs")
    func singleUserObject() throws {
        let singleData = Data("""
        {
          "subsonic-response": {
            "status": "ok",
            "nowPlaying": {
              "entry": {
                "id": 987,
                "title": "Vardel",
                "artist": "Bram Keyworth",
                "album": "Field Samples",
                "minutesAgo": "2",
                "username": "solo",
                "playerName": "Airsonic Web",
                "suffix": "ogg"
              }
            }
          }
        }
        """.utf8)

        let entries = try ServerNowPlayingParser.parse(data: singleData)
        #expect(entries.count == 1)
        #expect(entries[0].username == "solo")
        #expect(entries[0].songID == "987")
        #expect(entries[0].minutesAgo == 2)
        #expect(entries[0].playerName == "Airsonic Web")
        #expect(entries[0].formatBadgeText == "OGG")

        let duplicateData = Data("""
        {
          "subsonic-response": {
            "status": "ok",
            "nowPlaying": {
              "entry": [
                {"id": "1", "title": "Song", "username": "u", "minutesAgo": 0},
                {"id": "1", "title": "Song", "username": "u", "minutesAgo": 0}
              ]
            }
          }
        }
        """.utf8)
        let dupes = try ServerNowPlayingParser.parse(data: duplicateData)
        #expect(dupes.count == 2)
        #expect(dupes[0].id != dupes[1].id)
    }

    @Test("Handles empty nowPlaying variants gracefully")
    func emptyResponses() throws {
        let payloads = [
            #"{"subsonic-response":{"status":"ok","nowPlaying":{}}}"#,
            #"{"subsonic-response":{"status":"ok","nowPlaying":""}}"#,
            #"{"subsonic-response":{"status":"ok","nowPlaying":{"entry":[]}}}"#,
            #"{"subsonic-response":{"status":"ok"}}"#,
        ]
        for json in payloads {
            let parsed = try ServerNowPlayingParser.parse(data: Data(json.utf8))
            #expect(parsed.isEmpty)
        }
    }

    @Test("Handles missing optional fields, placeholders, and error envelopes")
    func optionalFieldsAndErrors() throws {
        let minimalData = Data("""
        {
          "subsonic-response": {
            "status": "ok",
            "nowPlaying": {
              "entry": {
                "username": "guest",
                "path": "Ambient/01 Rain.wav",
                "artist": "[Unknown Artist]",
                "album": "[Unknown Album]",
                "minutesAgo": -5,
                "duration": 0,
                "bitRate": 0
              }
            }
          }
        }
        """.utf8)

        let entries = try ServerNowPlayingParser.parse(data: minimalData)
        #expect(entries.count == 1)
        let entry = entries[0]
        #expect(entry.username == "guest")
        #expect(entry.title == "01 Rain")
        #expect(entry.playerName == nil)
        #expect(entry.songID == nil)
        #expect(entry.artist == nil)
        #expect(entry.album == nil)
        #expect(entry.duration == nil)
        #expect(entry.suffix == nil)
        #expect(entry.bitRate == nil)
        #expect(entry.minutesAgo == 0)
        #expect(entry.subtitleText == nil)
        #expect(entry.formatBadgeText == nil)

        let authFail = Data(#"{"subsonic-response":{"status":"failed","error":{"code":40,"message":"Wrong password"}}}"#.utf8)
        #expect(throws: ServerAdmin.Failure.authenticationFailed) {
            try ServerNowPlayingParser.parse(data: authFail)
        }

        #expect(throws: ServerAdmin.Failure.invalidResponse) {
            try ServerNowPlayingParser.parse(data: Data("not-json".utf8))
        }
    }

    @Test("Resolves song in LibraryCatalog by hashed ID, carried path, or bounded title/artist match")
    func resolveCatalogSong() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let sourceID = "sub-1"
        let relativePath = "/songs/srv-42.flac"
        let hashedID = SHA256.hash(data: Data("\(sourceID):\(relativePath)".utf8))
            .prefix(16).map { String(format: "%02x", $0) }.joined()

        let byHash = Song(
            id: hashedID,
            title: " Tall Samples ",
            albumTitle: "Tall Samples",
            artistName: "Ollie Brasswick",
            duration: 286,
            fileFormat: .flac,
            filePath: relativePath,
            sourceID: sourceID
        )
        let carried = Song(
            id: "legacy-carried-id",
            title: "My Sample Things",
            albumTitle: "My Sample Things",
            artistName: "Ollie Brasswick",
            duration: 821,
            fileFormat: .flac,
            filePath: "/songs/srv-99.flac",
            sourceID: sourceID
        )
        let fallbackByMeta = Song(
            id: "meta-only-id",
            title: "Placeholder Nocturne",
            albumTitle: "Sample Suite",
            artistName: "Camille Musterel",
            duration: 305,
            fileFormat: .mp3,
            filePath: "/songs/other-id.mp3",
            sourceID: sourceID
        )
        let otherSourceSong = Song(
            id: "other-src-id",
            title: "Unrelated Server Track",
            artistName: "Someone",
            duration: 180,
            fileFormat: .mp3,
            filePath: "/songs/srv-777.mp3",
            sourceID: "sub-2"
        )
        try catalog.apply(upserts: [byHash, carried, fallbackByMeta, otherSourceSong])

        let entryByID = ServerNowPlayingEntry(
            id: "1", username: "alice", songID: "srv-42", title: "Tall Samples", suffix: "mp3"
        )
        #expect(try ServerNowPlayingParser.resolveCatalogSong(for: entryByID, sourceID: sourceID, in: catalog)?.id == hashedID)

        let entryCarried = ServerNowPlayingEntry(
            id: "2", username: "bob", songID: "srv-99", title: "My Sample Things", suffix: "flac"
        )
        #expect(try ServerNowPlayingParser.resolveCatalogSong(for: entryCarried, sourceID: sourceID, in: catalog)?.id == "legacy-carried-id")

        let entryByTitleArtist = ServerNowPlayingEntry(
            id: "3", username: "carol", songID: "reindexed-id", title: "Placeholder Nocturne", artist: "Camille Musterel"
        )
        #expect(try ServerNowPlayingParser.resolveCatalogSong(for: entryByTitleArtist, sourceID: sourceID, in: catalog)?.id == "meta-only-id")

        let entryFromOtherSource = ServerNowPlayingEntry(
            id: "4", username: "dave", songID: "srv-777", title: "Unrelated Server Track", artist: "Someone"
        )
        #expect(try ServerNowPlayingParser.resolveCatalogSong(for: entryFromOtherSource, sourceID: sourceID, in: catalog) == nil)
    }
}
