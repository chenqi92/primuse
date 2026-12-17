import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class SubsonicCatalogEnrichmentTests: XCTestCase {
    func testNavidromeDuplicatesUseStoredPathsAndKeepPlaybackIdentities() async throws {
        let (connector, session) = makeSource(host: "duplicates.invalid", store: nil)
        defer { session.invalidateAndCancel() }
        let response = #"""
        [
          {"id":"a-42","title":"Night","artist":"Sky","duration":180,"suffix":"dsf","path":"Archive/Disc 1/01 #3.dsf"},
          {"id":"b-43","title":"Night","artist":"Sky","duration":180,"suffix":"flac","path":"/音乐/夜空/01.flac"}
        ]
        """#
        let children = try JSONDecoder().decode([SubsonicChild].self, from: Data(response.utf8))
        let dsf = await connector.buildSong(from: children[0])
        let flac = await connector.buildSong(from: children[1])
        let source = MusicSource(id: dsf.sourceID, name: "Navidrome", type: .navidrome)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = try LibraryCatalog(path: directory.appendingPathComponent("library.sqlite").path)
        try catalog.apply(upserts: [dsf, flac])
        let reader = LibraryCatalogReader(catalog: { catalog })
        let groups = try await DuplicateCatalogScan.detect(reader: reader)
        XCTAssertEqual(groups.count, 1)
        let group = try XCTUnwrap(groups.first)
        XCTAssertEqual(group.count, 2)
        for (original, child) in zip([dsf, flac], children) {
            let song = try XCTUnwrap(group.songs.first { $0.id == original.id })
            let location = DuplicateSongLocation(song: song, source: source)
            let expected = try XCTUnwrap(child.path)
            XCTAssertEqual(location.path, expected)
            XCTAssertEqual(location.label, "Navidrome  \(expected)")
            XCTAssertEqual(song.filePath, original.filePath)
            XCTAssertEqual(SubsonicStreamResolver.songID(from: song.filePath), child.id)
        }
    }

    func testMissingAndUnsafeNavidromePathsNeverOfferPlaybackRoutesForCopying() {
        let source = MusicSource(name: "Navidrome", type: .navidrome)
        var song = Song(id: "local", title: "Night", fileFormat: .flac, filePath: "/songs/track.a-42.flac", sourceID: source.id)
        for value in [nil, " ", "https://user:secret@server/stream?token=secret",
                      "/rest/stream?u=listener&t=secret", "/rest/stream%3Fp%3Dsecret"] {
            song.serverFilePath = value
            let location = DuplicateSongLocation(song: song, source: source)
            XCTAssertNil(location.path)
            XCTAssertEqual(location.label, "Navidrome  ID track.a-42")
        }
        song.filePath = "/songs/unsafe?token=secret.flac"
        XCTAssertEqual(DuplicateSongLocation(song: song, source: source).label, "Navidrome")
        XCTAssertNil(DuplicateSongLocation(song: song, source: nil).path)
        song.serverFilePath = "01 Night.flac"
        XCTAssertEqual(DuplicateSongLocation(song: song, source: source).path, "01 Night.flac")
    }

    func testDuplicateFileSourceLabelsExcludeURLCredentials() {
        let source = MusicSource(name: "NAS", type: .webdav)
        let song = Song(id: "local", title: "Night", fileFormat: .flac,
                        filePath: "https://user:secret@server/Music/01%20Night.flac?token=secret#private", sourceID: source.id)
        let location = DuplicateSongLocation(song: song, source: source)
        XCTAssertEqual(location.label, "NAS  /Music/01 Night.flac")
        XCTAssertEqual(location.path, "/Music/01 Night.flac")
    }

    func testSlowAlbumsDoNotBlockFirstSongsAndNextPageIsPrefetched() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        CatalogEnrichmentURLProtocol.configure(host: host, holdOffset: 0)
        let (source, session) = makeSource(host: host, store: nil)
        defer { session.invalidateAndCancel(); CatalogEnrichmentURLProtocol.remove(host) }
        let scanID = UUID()
        try await source.beginCatalogEnrichment(scanID: scanID, revision: "r1")
        let arrived = expectation(description: "first songs before album response")
        let task = Task {
            let page = try await source.songCatalogPage(from: "/", offset: 0)
            arrived.fulfill()
            return page
        }
        await fulfillment(of: [arrived], timeout: 3)
        CatalogEnrichmentURLProtocol.release(host)
        let page = try await task.value
        XCTAssertEqual(page.itemIDs, ["song-0"])
        let enrichmentValue = try await source.finishCatalogEnrichment(scanID: scanID, progress: nil)
        let enrichment = try XCTUnwrap(enrichmentValue)
        let enriched = enrichment.applying(to: try XCTUnwrap(page.songs.first?.song))
        XCTAssertEqual(enriched.albumArtistName, "Various Artists")
        let type = try XCTUnwrap(enriched.contentMetadata?.releaseType)
        XCTAssertEqual(AlbumReleaseClassification.categories(title: "纸灯", releaseTypes: [type]), [.singleEP, .live])
        XCTAssertEqual(enriched.serverAlbumDateAdded, Date(timeIntervalSince1970: 1_577_836_800))
        XCTAssertTrue(CatalogEnrichmentURLProtocol.offsets(host, albums: false).contains(1))
        XCTAssertEqual(CatalogEnrichmentURLProtocol.offsets(host, albums: true), [0, 1, 2])
        await source.endCatalogEnrichment(scanID: scanID)
    }

    func testRecreatedConnectorUsesCompleteSharedAlbumCache() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        CatalogEnrichmentURLProtocol.configure(host: host)
        let store = try SubsonicAlbumCatalogStore(path: ":memory:")
        for _ in 0..<2 {
            let (source, session) = makeSource(host: host, store: store)
            let id = UUID()
            try await source.beginCatalogEnrichment(scanID: id, revision: "r1")
            let page = try await source.songCatalogPage(from: "/", offset: 0)
            let enrichment = try await source.finishCatalogEnrichment(scanID: id, progress: nil)
            XCTAssertEqual(enrichment?.applying(to: page.songs[0].song).albumArtistName, "Various Artists")
            await source.endCatalogEnrichment(scanID: id)
            session.invalidateAndCancel()
        }
        XCTAssertEqual(CatalogEnrichmentURLProtocol.offsets(host, albums: true), [0, 1, 2])
        CatalogEnrichmentURLProtocol.remove(host)
    }

    func testCancelledAlbumWalkResumesAndOldCleanupCannotCancelNewScan() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        CatalogEnrichmentURLProtocol.configure(host: host, holdOffset: 1)
        let store = try SubsonicAlbumCatalogStore(path: ":memory:")
        let (source, session) = makeSource(host: host, store: store)
        defer { session.invalidateAndCancel(); CatalogEnrichmentURLProtocol.remove(host) }
        let firstID = UUID()
        try await source.beginCatalogEnrichment(scanID: firstID, revision: "r1")
        _ = try await source.songCatalogPage(from: "/", offset: 0)
        for _ in 0..<100 where !CatalogEnrichmentURLProtocol.offsets(host, albums: true).contains(1) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(CatalogEnrichmentURLProtocol.offsets(host, albums: true), [0, 1])
        await source.endCatalogEnrichment(scanID: firstID)
        CatalogEnrichmentURLProtocol.release(host)
        let secondID = UUID()
        try await source.beginCatalogEnrichment(scanID: secondID, revision: "r1")
        await source.endCatalogEnrichment(scanID: firstID)
        let result = try await source.finishCatalogEnrichment(scanID: secondID, progress: nil)
        XCTAssertEqual(result?.albums.count, 2)
        XCTAssertEqual(CatalogEnrichmentURLProtocol.offsets(host, albums: true), [0, 1, 0, 1, 2])
        await source.endCatalogEnrichment(scanID: secondID)
    }

    func testExcludedLibrariesStayExcludedDuringParallelAlbumRead() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        CatalogEnrichmentURLProtocol.configure(host: host, multipleLibraries: true)
        let (source, session) = makeSource(host: host, store: nil, excluded: ["1"])
        defer { session.invalidateAndCancel(); CatalogEnrichmentURLProtocol.remove(host) }
        let id = UUID()
        try await source.beginCatalogEnrichment(scanID: id, revision: "r1")
        let page = try await source.songCatalogPage(from: "/", offset: 0)
        let result = try await source.finishCatalogEnrichment(scanID: id, progress: nil)
        XCTAssertEqual(result?.applying(to: page.songs[0].song).serverLibraryID, "2")
        XCTAssertEqual(Set(CatalogEnrichmentURLProtocol.scopes(host)), ["2"])
        await source.endCatalogEnrichment(scanID: id)
    }

    func testOpenSubsonicMultiAlbumArtistsPreservedAcrossCatalogAndEnrichment() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        CatalogEnrichmentURLProtocol.configure(host: host, multiAlbumArtists: true)
        let (source, session) = makeSource(host: host, store: nil)
        defer { session.invalidateAndCancel(); CatalogEnrichmentURLProtocol.remove(host) }
        let id = UUID()
        try await source.beginCatalogEnrichment(scanID: id, revision: "r1")
        let page = try await source.songCatalogPage(from: "/", offset: 0)
        XCTAssertEqual(page.songs.count, 2)
        let tagged = try XCTUnwrap(page.songs.first { $0.song.title == "Joint Track" }?.song)
        let untagged = try XCTUnwrap(page.songs.first { $0.song.title == "Untagged Cut" }?.song)
        XCTAssertEqual(tagged.albumArtistName, "Testo MC • VZT Testora")
        XCTAssertEqual(tagged.sourceAlbumArtistNames, ["Testo MC", "VZT Testora"])
        XCTAssertEqual(tagged.sourceArtistNames, ["Testo MC", "VZT Testora"])
        XCTAssertEqual(tagged.contentMetadata?.artistCredits?.compactMap(\.sourceArtistID), ["ar-testo", "ar-vzt"])
        XCTAssertEqual(tagged.displayArtistName(), "Testo MC • VZT Testora")

        let enrichment = try await source.finishCatalogEnrichment(scanID: id, progress: nil)
        let enrichedTagged = try XCTUnwrap(enrichment?.applying(to: tagged))
        let enrichedUntagged = try XCTUnwrap(enrichment?.applying(to: untagged))
        XCTAssertEqual(enrichedTagged.contentMetadata?.artistCredits, tagged.contentMetadata?.artistCredits)
        XCTAssertEqual(enrichedTagged.sourceAlbumArtistNames, ["Testo MC", "VZT Testora"])
        XCTAssertEqual(enrichedUntagged.albumArtistName, "Testo MC • VZT Testora")
        XCTAssertEqual(enrichedUntagged.sourceAlbumArtistNames, ["Testo MC", "VZT Testora"])
        await source.endCatalogEnrichment(scanID: id)
    }

    func testScanStatusCompatibilityHandlesPluginPayloadsAndNonSubsonicSearch3FallsBack() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        CatalogEnrichmentURLProtocol.configure(host: host, scanStatusMode: .numericPlugin)
        let (numericSource, numericSession) = makeSource(host: host, store: nil)
        defer {
            numericSession.invalidateAndCancel()
            CatalogEnrichmentURLProtocol.remove(host)
        }
        let revision = try await numericSource.stableSongCatalogRevision()
        XCTAssertEqual(revision, "1700000000000|128")

        CatalogEnrichmentURLProtocol.configure(
            host: host,
            scanStatusMode: .nonSubsonicJSON,
            nonSubsonicSearch3: true
        )
        let (pluginSource, pluginSession) = makeSource(host: host, store: nil)
        defer { pluginSession.invalidateAndCancel() }
        let omittedRevision = try await pluginSource.stableSongCatalogRevision()
        XCTAssertNil(omittedRevision)

        do {
            _ = try await pluginSource.songCatalogPage(from: "/", offset: 0)
            XCTFail("Expected non-Subsonic search3 body to fall back via PagedSongCatalogError.unavailable")
        } catch let error as PagedSongCatalogError {
            XCTAssertEqual(error, .unavailable)
        }
    }

    func testExpectedSongCatalogCountReflectsScanStatusAndLibraryExclusions() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        CatalogEnrichmentURLProtocol.configure(
            host: host,
            multipleLibraries: true,
            scanStatusMode: .numericPlugin
        )
        defer { CatalogEnrichmentURLProtocol.remove(host) }

        let (fullSource, fullSession) = makeSource(host: host, store: nil)
        defer { fullSession.invalidateAndCancel() }
        let fullCount = try await fullSource.expectedSongCatalogCount()
        XCTAssertEqual(fullCount, 128)

        let (partialSource, partialSession) = makeSource(host: host, store: nil, excluded: ["1"])
        defer { partialSession.invalidateAndCancel() }
        let partialCount = try await partialSource.expectedSongCatalogCount()
        XCTAssertNil(partialCount)

        let (emptySource, emptySession) = makeSource(host: host, store: nil, excluded: ["1", "2"])
        defer { emptySession.invalidateAndCancel() }
        let emptyCount = try await emptySource.expectedSongCatalogCount()
        XCTAssertEqual(emptyCount, 0)
    }

    private func makeSource(host: String, store: SubsonicAlbumCatalogStore?, excluded: Set<String> = []) -> (SubsonicSource, URLSession) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CatalogEnrichmentURLProtocol.self]
        let session = URLSession(configuration: config)
        return (SubsonicSource(sourceID: UUID().uuidString, sourceType: .navidrome, host: host, port: nil,
                               useSsl: true, basePath: nil, username: "qa", password: "qa",
                               excludedLibraryIDs: excluded, session: session, albumCatalogStore: store), session)
    }
}

private final class CatalogEnrichmentURLProtocol: URLProtocol, @unchecked Sendable {
    enum ScanStatusMode {
        case unsupported
        case numericPlugin
        case nonSubsonicJSON
    }
    private struct State {
        var holdOffset: Int?
        var multipleLibraries = false
        var multiAlbumArtists = false
        var scanStatusMode: ScanStatusMode = .unsupported
        var nonSubsonicSearch3 = false
        var scopes: [String] = []
        var albumOffsets: [Int] = []
        var songOffsets: [Int] = []
        var pending: [CatalogEnrichmentURLProtocol] = []
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var states: [String: State] = [:]
    private var pendingBody: [String: Any] = [:]
    private var stopped = false
    static func configure(
        host: String,
        holdOffset: Int? = nil,
        multipleLibraries: Bool = false,
        multiAlbumArtists: Bool = false,
        scanStatusMode: ScanStatusMode = .unsupported,
        nonSubsonicSearch3: Bool = false
    ) {
        lock.withLock {
            states[host] = State(
                holdOffset: holdOffset,
                multipleLibraries: multipleLibraries,
                multiAlbumArtists: multiAlbumArtists,
                scanStatusMode: scanStatusMode,
                nonSubsonicSearch3: nonSubsonicSearch3
            )
        }
    }
    static func scopes(_ host: String) -> [String] { lock.withLock { states[host]?.scopes ?? [] } }
    static func offsets(_ host: String, albums: Bool) -> [Int] {
        lock.withLock { albums ? states[host]?.albumOffsets ?? [] : states[host]?.songOffsets ?? [] }
    }
    static func remove(_ host: String) { _ = lock.withLock { states.removeValue(forKey: host) } }
    static func release(_ host: String) {
        let pending = lock.withLock {
            let pending = states[host]?.pending ?? []
            states[host]?.pending = []
            states[host]?.holdOffset = nil
            return pending
        }
        for request in pending { request.respond(request.pendingBody) }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ key: String) -> String? { query.first { $0.name == key }?.value }
        switch url.lastPathComponent {
        case "ping.view": respond(["type": "navidrome", "openSubsonic": true])
        case "getMusicFolders.view":
            let multiple = Self.lock.withLock { Self.states[host]?.multipleLibraries == true }
            var folders: [[String: Any]] = [["id": 1, "name": "Music"]]
            if multiple { folders.append(["id": 2, "name": "Audiobooks"]) }
            respond(["musicFolders": ["musicFolder": folders]])
        case "getScanStatus.view":
            let mode = Self.lock.withLock { Self.states[host]?.scanStatusMode ?? .unsupported }
            switch mode {
            case .unsupported:
                respond(["error": ["code": 70, "message": "Unsupported fixture"]])
            case .numericPlugin:
                respond(["scanStatus": ["count": "128", "lastScan": 1_700_000_000_000]])
            case .nonSubsonicJSON:
                respondRaw(Data(#"{"code":404,"message":"getScanStatus not implemented"}"#.utf8))
            }
        case "search3.view":
            if Self.lock.withLock({ Self.states[host]?.nonSubsonicSearch3 == true }) {
                respondRaw(Data(#"{"code":404,"message":"search3 not implemented"}"#.utf8))
                return
            }
            let albums = value("songCount") == "0"
            let offset = Int(value(albums ? "albumOffset" : "songOffset") ?? "0") ?? 0
            let multiAlbumArtists = Self.lock.withLock { Self.states[host]?.multiAlbumArtists == true }
            let body: [String: Any]
            if multiAlbumArtists {
                if albums {
                    body = ["searchResult3": ["album": offset == 0 ? [[
                        "id": "lap-2",
                        "name": "Lampen aus Papier 2",
                        "artist": "Testo MC • VZT Testora",
                        "artists": [["id": "ar-testo", "name": "Testo MC"], ["id": "ar-vzt", "name": "VZT Testora"]],
                        "created": "2020-01-01T00:00:00Z"
                    ]] : []]]
                } else {
                    body = ["searchResult3": ["song": offset == 0 ? [
                        [
                            "id": "song-joint",
                            "albumId": "lap-2",
                            "album": "Lampen aus Papier 2",
                            "title": "Joint Track",
                            "artist": "Testo MC • VZT Testora",
                            "displayArtist": "Testo MC • VZT Testora",
                            "artists": [["id": "ar-testo", "name": "Testo MC"], ["id": "ar-vzt", "name": "VZT Testora"]],
                            "displayAlbumArtist": "Testo MC • VZT Testora",
                            "albumArtists": [["id": "ar-testo", "name": "Testo MC"], ["id": "ar-vzt", "name": "VZT Testora"]],
                            "suffix": "m4a"
                        ],
                        [
                            "id": "song-untagged",
                            "albumId": "lap-2",
                            "album": "Lampen aus Papier 2",
                            "title": "Untagged Cut",
                            "artist": "Testo MC",
                            "suffix": "m4a"
                        ]
                    ] : []]]
                }
            } else if albums {
                body = ["searchResult3": ["album": offset < 2 ? [["id": "album-\(offset)", "artist": "Various Artists", "created": "2020-01-01T00:00:00Z", "releaseTypes": ["single", "live"]]] : []]]
            } else {
                body = ["searchResult3": ["song": offset < 2 ? [["id": "song-\(offset)", "albumId": "album-\(offset)", "title": "Song", "artist": "Soloist", "suffix": "mp3"]] : []]]
            }
            pendingBody = body
            let held = Self.lock.withLock {
                Self.states[host]?.scopes.append(value("musicFolderId") ?? "")
                if albums { Self.states[host]?.albumOffsets.append(offset) }
                else { Self.states[host]?.songOffsets.append(offset) }
                if albums, Self.states[host]?.holdOffset == offset {
                    Self.states[host]?.pending.append(self)
                    return true
                }
                return false
            }
            if !held { respond(body) }
        default: respond(["error": ["code": 70, "message": "Unsupported fixture"]])
        }
    }
    override func stopLoading() { Self.lock.withLock { stopped = true } }
    private func respond(_ body: [String: Any]) {
        var body = body
        body["status"] = body["error"] == nil ? "ok" : "failed"
        let data = try! JSONSerialization.data(withJSONObject: ["subsonic-response": body])
        respondRaw(data)
    }
    private func respondRaw(_ data: Data) {
        guard !Self.lock.withLock({ stopped }), let url = request.url else { return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
