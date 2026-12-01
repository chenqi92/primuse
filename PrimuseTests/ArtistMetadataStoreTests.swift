import XCTest
import PrimuseKit
@testable import Primuse

@MainActor
final class ArtistMetadataStoreTests: XCTestCase {
    private static func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseArtistMetadataTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private nonisolated static func response(url: URL, status: Int = 200) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    func testResolveArtistDisambiguatesWithAlbumsAndFetchesProfileSummaryAndPortrait() async throws {
        let usMBID = "5b11f4ce-a62d-471e-81fc-a69a8278c7da"
        let ukMBID = "22222222-2222-2222-2222-222222222222"

        let client = WikipediaInsightClient(loader: { request in
            let url = try XCTUnwrap(request.url)
            let path = url.path
            let query = url.query ?? ""
            if url.host == "musicbrainz.org", path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "ws/2/artist" {
                let body = """
                {"artists":[
                  {"id":"\(usMBID)","name":"Nirvana"},
                  {"id":"\(ukMBID)","name":"Nirvana","disambiguation":"UK band"}
                ]}
                """
                return (Data(body.utf8), Self.response(url: url))
            }
            if url.host == "musicbrainz.org", path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "ws/2/release-group" {
                XCTAssertTrue(query.contains("Nevermind"))
                let body = """
                {"release-groups":[
                  {"id":"g1","title":"Nevermind","artist-credit":[
                    {"name":"Nirvana","artist":{"id":"\(usMBID)","name":"Nirvana"}}
                  ]}
                ]}
                """
                return (Data(body.utf8), Self.response(url: url))
            }
            if url.host == "musicbrainz.org", path == "/ws/2/artist/\(usMBID)" {
                let body = """
                {
                  "id":"\(usMBID)",
                  "name":"Nirvana",
                  "type":"Group",
                  "country":"US",
                  "begin-area":{"name":"Aberdeen"},
                  "area":{"name":"United States"},
                  "life-span":{"begin":"1987","end":"1994","ended":true},
                  "relations":[
                    {"type":"member of band","direction":"backward","ended":true,"attributes":["vocals"],
                     "artist":{"id":"aaaa1111-1111-1111-1111-111111111111","name":"Kurt Cobain"}},
                    {"type":"wikidata","url":{"resource":"https://www.wikidata.org/wiki/Q11649"}},
                    {"type":"official homepage","url":{"resource":"https://www.nirvana.com"}}
                  ]
                }
                """
                return (Data(body.utf8), Self.response(url: url))
            }
            if url.host == "www.wikidata.org" {
                let body = """
                {"entities":{"Q11649":{
                  "sitelinks":{"enwiki":{"title":"Nirvana (band)"}},
                  "claims":{"P18":[{"rank":"preferred","mainsnak":{"snaktype":"value","datavalue":{"value":"Nirvana_1992.jpg"}}}]}
                }}}
                """
                return (Data(body.utf8), Self.response(url: url))
            }
            if url.host == "en.wikipedia.org" {
                let body = """
                {"type":"standard","extract":"American rock band formed in Aberdeen.","content_urls":{"desktop":{"page":"https://en.wikipedia.org/wiki/Nirvana_(band)"}}}
                """
                return (Data(body.utf8), Self.response(url: url))
            }
            if url.host == "commons.wikimedia.org" {
                let body = """
                {"query":{"pages":{"99":{"imageinfo":[{
                  "thumburl":"https://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/Nirvana_1992.jpg/1024px-Nirvana_1992.jpg",
                  "descriptionurl":"https://commons.wikimedia.org/wiki/File:Nirvana_1992.jpg",
                  "extmetadata":{
                    "LicenseShortName":{"value":"CC BY-SA 4.0"},
                    "Artist":{"value":"Jane Photographer"}
                  }
                }]}}}}
                """
                return (Data(body.utf8), Self.response(url: url))
            }
            XCTFail("Unexpected URL: \(url)")
            return (Data(), Self.response(url: url, status: 404))
        }, musicBrainzSpacing: 0)

        let resolved = try await client.resolveArtist(
            name: "Nirvana",
            albums: [.init(title: "Nevermind", year: 1991)],
            recordID: "artist:nirvana",
            languageCode: "en",
            includeSummary: true,
            includePortrait: true
        )

        let profile = try XCTUnwrap(resolved.profile)
        XCTAssertEqual(profile.musicBrainzID, usMBID)
        XCTAssertEqual(profile.origin, "Aberdeen, United States")
        XCTAssertEqual(profile.members.map(\.name), ["Kurt Cobain"])
        XCTAssertEqual(profile.portrait?.author, "Jane Photographer")
        XCTAssertEqual(profile.portrait?.licenseName, "CC BY-SA 4.0")
        XCTAssertTrue(profile.links.contains { $0.kind == .wikipedia })
        XCTAssertEqual(resolved.summary?.summary, "American rock band formed in Aberdeen.")
    }

    func testArtistMetadataStoreFetchesPortraitAndPersistsCache() async throws {
        let dir = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let storageURL = dir.appendingPathComponent("artist-metadata.json")
        let mbid = "11111111-1111-1111-1111-111111111111"

        let client = WikipediaInsightClient(loader: { request in
            let url = try XCTUnwrap(request.url)
            if url.host == "musicbrainz.org", url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "ws/2/artist" {
                return (Data(#"{"artists":[{"id":"11111111-1111-1111-1111-111111111111","name":"Solo Artist"}]}"#.utf8), Self.response(url: url))
            }
            if url.host == "musicbrainz.org", url.path == "/ws/2/artist/\(mbid)" {
                let body = """
                {"id":"\(mbid)","name":"Solo Artist","type":"Person","country":"JP",
                 "relations":[{"type":"wikidata","url":{"resource":"https://www.wikidata.org/wiki/Q42"}}]}
                """
                return (Data(body.utf8), Self.response(url: url))
            }
            if url.host == "www.wikidata.org" {
                let body = """
                {"entities":{"Q42":{"claims":{"P18":[{"rank":"normal","mainsnak":{"snaktype":"value","datavalue":{"value":"Solo.jpg"}}}]}}}}
                """
                return (Data(body.utf8), Self.response(url: url))
            }
            if url.host == "commons.wikimedia.org" {
                let body = """
                {"query":{"pages":{"1":{"imageinfo":[{
                  "thumburl":"https://upload.wikimedia.org/wikipedia/commons/thumb/1/11/Solo.jpg/1024px-Solo.jpg",
                  "descriptionurl":"https://commons.wikimedia.org/wiki/File:Solo.jpg",
                  "extmetadata":{"LicenseShortName":{"value":"CC0"}}
                }]}}}}
                """
                return (Data(body.utf8), Self.response(url: url))
            }
            return (Data(), Self.response(url: url, status: 404))
        }, musicBrainzSpacing: 0)

        var fetchedArtistIDs: [String] = []
        let store = ArtistMetadataStore(
            storageURL: storageURL,
            client: client,
            portraitFetcher: { _, artistID, _ in
                await MainActor.run { fetchedArtistIDs.append(artistID) }
                return Data([0xFF, 0xD8, 0xFF, 0xD9])
            }
        )

        await store.loadIfNeeded(
            artistID: "artist-id-1",
            artistName: "Solo Artist",
            albums: [],
            allowNetwork: true,
            fetchPortraitIfEligible: true
        )

        let record = try XCTUnwrap(store.record(forArtistName: "Solo Artist"))
        XCTAssertEqual(record.musicBrainzID, mbid)
        XCTAssertEqual(record.countryCode, "JP")
        XCTAssertEqual(record.portrait?.licenseName, "CC0")
        XCTAssertEqual(fetchedArtistIDs, ["artist-id-1"])
    }

    func testSimilarArtistsServiceCachesAndMatchesLibraryArtistsExcludingSelf() async throws {
        let dir = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let library = MusicLibrary(storageDirectory: dir)
        await library.whenReady()
        library.addSongs([
            Song(id: "s1", title: "Track 1", albumTitle: "OK Computer", artistName: "Radiohead", duration: 200, fileFormat: .flac, filePath: "/a.flac", sourceID: "local"),
            Song(id: "s2", title: "Track 2", albumTitle: "The Eraser", artistName: "Thom Yorke", duration: 200, fileFormat: .flac, filePath: "/b.flac", sourceID: "local"),
            Song(id: "s3", title: "Track 3", albumTitle: "Parklife", artistName: "Blur", duration: 200, fileFormat: .flac, filePath: "/c.flac", sourceID: "local"),
        ])
        _ = await library.catalogReaderCaughtUp()

        var calls = 0
        let service = SimilarArtistsService(fetchSimilar: { _, _ in
            await MainActor.run { calls += 1 }
            return [
                .init(name: "Radiohead", match: 1.0, lastFmURL: nil),
                .init(name: "Thom Yorke", match: 0.9, lastFmURL: nil),
                .init(name: "Not In Library", match: 0.85, lastFmURL: nil),
                .init(name: "Blur", match: 0.7, lastFmURL: nil),
                .init(name: "blur", match: 0.6, lastFmURL: nil),
            ]
        })

        let first = await service.similarArtists(for: "Radiohead")
        let second = await service.similarArtists(for: "radiohead")
        XCTAssertEqual(first, second)
        XCTAssertEqual(calls, 1)

        let seed = try XCTUnwrap(library.visibleArtist(named: "Radiohead"))
        let matched = SimilarArtistsService.matchingLibraryArtists(
            for: seed,
            candidates: first,
            in: library
        )
        XCTAssertEqual(matched.map(\.name), ["Thom Yorke", "Blur"])
    }
}
