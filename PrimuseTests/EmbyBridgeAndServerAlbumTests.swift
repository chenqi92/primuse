import Foundation
import XCTest
@testable import Primuse
@testable import PrimuseKit

final class EmbyBridgeAndServerAlbumTests: XCTestCase {
    private final class RequestRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []

        func record(_ request: URLRequest) {
            guard let url = request.url else { return }
            let query = url.query.map { "?\($0)" } ?? ""
            lock.withLock { paths.append(url.path + query) }
        }

        func snapshot() -> [String] {
            lock.withLock { paths }
        }
    }

    private final class RangeRecorderConnector: MusicSourceConnector, @unchecked Sendable {
        let sourceID: String
        private let payload: Data
        private let lock = NSLock()
        private var recorded: [(offset: Int64, length: Int64)] = []

        init(sourceID: String, payload: Data) {
            self.sourceID = sourceID
            self.payload = payload
        }

        func connect() async throws {}
        func disconnect() async {}
        func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
        func localURL(for path: String) async throws -> URL { URL(fileURLWithPath: "/dev/null") }
        func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
            AsyncThrowingStream { $0.finish() }
        }
        func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
            AsyncThrowingStream { $0.finish() }
        }

        func fetchRange(
            path: String,
            offset: Int64,
            length: Int64,
            priority: RangeFetchPriority
        ) async throws -> Data {
            lock.withLock { recorded.append((offset, length)) }
            let start = max(0, min(Int(offset), payload.count))
            let end = max(start, min(start + Int(length), payload.count))
            return payload.subdata(in: start..<end)
        }

        func requests() -> [(offset: Int64, length: Int64)] {
            lock.withLock { recorded }
        }
    }

    private static func jsonResponse(url: URL, status: Int = 200, body: String) -> (Data, URLResponse) {
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (Data(body.utf8), response)
    }

    // MARK: - 1. 128 KiB 阶梯起播与 64 KiB 尾块探测

    /// 服务器把「未知」写成无符号的 -1 或超大指数时，当作没有这个字段，不能触发整数转换陷阱。
    func testServerNumbersBeyondTheIntegerRangeDecodeAsMissing() throws {
        struct Row: Decodable {
            let short: Int?
            let wide: Int64?
            enum CodingKeys: String, CodingKey { case short, wide }
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                short = MediaServerFlexibleJSON.int(container, forKey: .short)
                wide = MediaServerFlexibleJSON.int64(container, forKey: .wide)
            }
        }
        for raw in ["18446744073709551615", "\"18446744073709551615\"", "1e30", "\"1e30\"", "\"inf\""] {
            let row = try JSONDecoder().decode(Row.self, from: Data("{\"short\":\(raw),\"wide\":\(raw)}".utf8))
            XCTAssertNil(row.short, raw)
            XCTAssertNil(row.wide, raw)
        }
        let row = try JSONDecoder().decode(Row.self, from: Data(#"{"short":"231.6","wide":2316000000.0}"#.utf8))
        XCTAssertEqual(row.short, 232)
        XCTAssertEqual(row.wide, 2_316_000_000)
    }

    func testAdaptiveStartupFetches128KiBFirstThenBridgesTo1MiBAndUses64KiBTail() async throws {
        let sourceID = "startup-window-\(UUID().uuidString)"
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(sourceID)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let oneMiB = 1_024 * 1_024
        let totalSize = 3 * oneMiB
        let payload = Data((0..<totalSize).map { UInt8(truncatingIfNeeded: $0 &* 17 &+ 3) })
        let connector = RangeRecorderConnector(sourceID: sourceID, payload: payload)
        let song = Song(
            id: "song-startup",
            title: "Fast Start",
            fileFormat: .mp3,
            filePath: "/Music/FastStart.mp3",
            sourceID: sourceID,
            fileSize: Int64(totalSize)
        )
        let cacheURL = tempDir.appendingPathComponent("fast.mp3")
        let ticket = CloudPlaybackSource.streamEpochTicket(sourceID: sourceID)

        let input = try XCTUnwrap(CloudPlaybackSource.makeInputSource(
            song: song,
            totalLength: Int64(totalSize),
            connector: connector,
            cacheURL: cacheURL,
            streamEpoch: ticket,
            prefetchAhead: 1,
            allowsTrailingFill: false,
            startupChunkBytes: CloudStartupChunkPolicy.startupChunkBytes
        ) as? CloudInputSourceObjC)

        var buffer = [UInt8](repeating: 0, count: 4_096)
        try input.open()
        try input.seek(toOffset: 0)
        let bytesRead = try buffer.withUnsafeMutableBytes { raw in
            try input.read(raw.baseAddress!, length: 4_096)
        }
        XCTAssertEqual(bytesRead, 4_096)
        XCTAssertEqual(Data(buffer), payload.subdata(in: 0..<4_096))

        // Wait briefly for tail (64 KiB) + bridge prefetch ([128 KiB ..< 1 MiB))
        try await Task.sleep(for: .milliseconds(200))
        let requests = connector.requests()
        XCTAssertTrue(
            requests.contains(where: { $0.offset == 0 && $0.length == 128 * 1_024 }),
            "Initial cold-start read should only pull 128 KiB, got \(requests)"
        )
        XCTAssertTrue(
            requests.contains(where: { $0.offset == Int64(totalSize - 64 * 1_024) && $0.length == 64 * 1_024 }),
            "MP3 tail probe should only pull last 64 KiB instead of 1 MiB, got \(requests)"
        )
        XCTAssertTrue(
            requests.contains(where: { $0.offset == 128 * 1_024 && $0.length == Int64(oneMiB - 128 * 1_024) }),
            "First ahead prefetch should bridge [128 KiB, 1 MiB) back onto the 1 MiB grid, got \(requests)"
        )
    }

    // MARK: - 2. Emby 非典型桥接源扫库、宽松解码与收藏/歌单在线入库

    func testAtypicalEmbyBridgeScansTolerantlyAndAdmitsFavoritesAndPlaylistPlayableSongs() async throws {
        let sourceID = "emby-bridge-\(UUID().uuidString)"
        let source = MediaServerSource(
            sourceID: sourceID,
            kind: .emby,
            host: "emby-bridge.invalid",
            port: 8096,
            useSsl: false,
            basePath: nil,
            username: "bridge-user",
            secret: "secret",
            authType: .password,
            requestDataLoader: { request in
                let url = request.url!
                let path = url.path
                let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let queryItems = components?.queryItems ?? []
                func query(_ name: String) -> String? {
                    queryItems.first(where: { $0.name == name })?.value
                }

                if path.hasSuffix("/System/Info/Public") {
                    return Self.jsonResponse(url: url, body: #"{"Id":"srv-bridge-1","ServerName":"Bridge"}"#)
                }
                if path.hasSuffix("/Users/AuthenticateByName") {
                    // Numeric User.Id from non-standard bridge
                    return Self.jsonResponse(url: url, body: #"{"AccessToken":"tok-bridge","User":{"Id":1001}}"#)
                }
                if path.hasSuffix("/Library/VirtualFolders/Query") {
                    return Self.jsonResponse(url: url, status: 404, body: #"{"error":"unsupported"}"#)
                }
                if path.hasSuffix("/Users/1001/Views") {
                    // Empty music view + pathless virtual mixed view with numeric Id
                    return Self.jsonResponse(url: url, body: """
                    {
                      "Items": [
                        {"Id": "empty-music", "Name": "Empty Local", "CollectionType": "music", "Locations": ["/empty"]},
                        {"Id": 2002, "Name": "Online Bridge", "CollectionType": null}
                      ]
                    }
                    """)
                }
                if path.hasSuffix("/Users/1001/Items") {
                    if query("Filters") == "IsFavorite" {
                        return Self.jsonResponse(url: url, body: """
                        {
                          "Items": [
                            {
                              "Id": 1974443814,
                              "Name": "灯塔",
                              "Album": "灯塔",
                              "AlbumId": 88001,
                              "AlbumArtist": "陈试声",
                              "ArtistItems": [{"Name": "陈试声", "Id": 6452}],
                              "RunTimeTicks": 2990000000.0,
                              "DateCreated": "2026-05-01 12:30:00",
                              "Path": "https://upstream.invalid/stream/1974443814.mp3",
                              "UserData": {"IsFavorite": 1}
                            },
                            {"Name": "Malformed Row Without Id"}
                          ],
                          "TotalRecordCount": 2
                        }
                        """)
                    }
                    if query("IncludeItemTypes") == "Playlist" {
                        return Self.jsonResponse(url: url, body: """
                        {"Items": [{"Id": 3001, "Name": "Bridge Daily"}], "TotalRecordCount": 1}
                        """)
                    }
                    if query("ParentId") == "empty-music" {
                        return Self.jsonResponse(url: url, body: #"{"Items":[],"TotalRecordCount":0}"#)
                    }
                    if query("ParentId") == "2002" {
                        // Reject SortBy=DateCreated probe with HTTP 400 to test probe fallback
                        if query("SortBy") == "DateCreated" {
                            return Self.jsonResponse(url: url, status: 400, body: #"{"error":"SortBy unsupported"}"#)
                        }
                        let start = Int(query("StartIndex") ?? "0") ?? 0
                        if start > 0 {
                            return Self.jsonResponse(url: url, body: #"{"Items":[],"TotalRecordCount":1}"#)
                        }
                        return Self.jsonResponse(url: url, body: """
                        {
                          "Items": [
                            {
                              "Id": 55001,
                              "Name": "某首歌",
                              "Album": "暮色航线",
                              "AlbumId": 77001,
                              "ArtistItems": [{"Name": "陈试声", "Id": 6452}],
                              "RunTimeTicks": 2690000000.5,
                              "DateCreated": "2026-06-01T08:00:00.1234567Z",
                              "MediaSources": [{"Id": 9001, "Container": "flac", "Size": "31457280"}]
                            }
                          ],
                          "TotalRecordCount": 1
                        }
                        """)
                    }
                }
                if path.hasSuffix("/Playlists/3001/Items") {
                    return Self.jsonResponse(url: url, body: """
                    {
                      "Items": [
                        {
                          "Id": 1974443999,
                          "Name": "晚风",
                          "Album": "纸船集",
                          "AlbumId": 88002,
                          "Artists": ["陈试声"],
                          "RunTimeTicks": 2260000000,
                          "Path": "https://upstream.invalid/stream/1974443999.flac"
                        }
                      ],
                      "TotalRecordCount": 1
                    }
                    """)
                }
                return Self.jsonResponse(url: url, body: #"{"Items":[],"TotalRecordCount":0}"#)
            }
        )

        let revision = try await source.stableSongCatalogRevision()
        XCTAssertNotNil(revision)
        let page = try await source.songCatalogPage(from: "/", offset: 0)
        XCTAssertEqual(page.songs.count, 1)
        XCTAssertEqual(page.songs.first?.song.title, "某首歌")
        XCTAssertEqual(page.songs.first?.song.fileFormat, .flac)
        XCTAssertEqual(page.songs.first?.song.serverCatalogAlbum?.id, "77001")

        let favorites = try await source.fetchServerFavorites()
        XCTAssertEqual(favorites.itemIDs, ["1974443814"])
        let favSong = try XCTUnwrap(favorites.playableSongs["1974443814"])
        XCTAssertEqual(favSong.title, "灯塔")
        XCTAssertEqual(favSong.serverCatalogAlbum?.id, "88001")
        XCTAssertEqual(favSong.isExternal, true)
        XCTAssertTrue(ExternalProgressiveStreamPolicy.isBridgeOrExternalSong(favSong))

        let playlists = try await source.fetchServerPlaylists { _ in }
        XCTAssertEqual(playlists.playlists.count, 1)
        let plSong = try XCTUnwrap(playlists.playlists.first?.playableSongs["1974443999"])
        XCTAssertEqual(plSong.title, "晚风")
        XCTAssertEqual(plSong.fileFormat, .flac)
        XCTAssertEqual(plSong.isExternal, true)
    }

    // MARK: - 3. Emby 全局在线搜索兜底与远端完整专辑拉取

    func testEmbyServerSearchFallsBackToRootAndFetchesFullRemoteAlbumTracks() async throws {
        let sourceID = "emby-search-\(UUID().uuidString)"
        let recorder = RequestRecorder()
        let source = MediaServerSource(
            sourceID: sourceID,
            kind: .emby,
            host: "emby-search.invalid",
            port: 8096,
            useSsl: false,
            basePath: nil,
            username: "u",
            secret: "p",
            authType: .password,
            requestDataLoader: { request in
                recorder.record(request)
                let url = request.url!
                let path = url.path
                let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                func query(_ name: String) -> String? {
                    queryItems.first(where: { $0.name == name })?.value
                }

                if path.hasSuffix("/System/Info/Public") {
                    return Self.jsonResponse(url: url, body: #"{"Id":"srv-search-1"}"#)
                }
                if path.hasSuffix("/Users/AuthenticateByName") {
                    return Self.jsonResponse(url: url, body: #"{"AccessToken":"tok-s","User":{"Id":"u1"}}"#)
                }
                if path.hasSuffix("/Library/VirtualFolders/Query") {
                    return Self.jsonResponse(url: url, body: #"{"Items":[]}"#)
                }
                if path.hasSuffix("/Users/u1/Views") {
                    return Self.jsonResponse(url: url, body: #"{"Items":[{"Id":"lib-1","Name":"Music","CollectionType":"music"}]}"#)
                }
                if path.hasSuffix("/Users/u1/Items") {
                    // Simulate online bridge where ParentId=lib-1 returns empty, but root searchTerm returns online tracks & albums
                    if query("searchTerm") != nil {
                        if query("ParentId") != nil {
                            return Self.jsonResponse(url: url, body: #"{"Items":[],"TotalRecordCount":0}"#)
                        }
                        if query("IncludeItemTypes") == "MusicAlbum" {
                            return Self.jsonResponse(url: url, body: """
                            {
                              "Items": [
                                {"Id": 9901, "Name": "月光练习曲", "AlbumArtist": "陈试声", "ProductionYear": 2001, "ChildCount": 3, "ImageTags": {"Primary": "tag1"}}
                              ]
                            }
                            """)
                        }
                        return Self.jsonResponse(url: url, body: """
                        {
                          "Items": [
                            {"Id": 990102, "Name": "试听歌", "Album": "月光练习曲", "AlbumId": 9901, "Artists": ["陈试声"], "IndexNumber": 9, "RunTimeTicks": 1980000000}
                          ]
                        }
                        """)
                    }
                    // Full album tracks exposed via AlbumIds fallback (ParentId=9901 empty)
                    if query("ParentId") == "9901" {
                        return Self.jsonResponse(url: url, body: #"{"Items":[]}"#)
                    }
                    if query("AlbumIds") == "9901" {
                        return Self.jsonResponse(url: url, body: """
                        {
                          "Items": [
                            {"Id": 990103, "Name": "某一首歌", "Album": "月光练习曲", "AlbumId": 9901, "Artists": ["陈试声"], "IndexNumber": 10, "ParentIndexNumber": 1, "RunTimeTicks": 3340000000},
                            {"Id": 990101, "Name": "晚风里的纸船", "Album": "月光练习曲", "AlbumId": 9901, "Artists": ["陈试声"], "IndexNumber": 1, "ParentIndexNumber": 1, "RunTimeTicks": 2340000000},
                            {"Id": 990102, "Name": "试听歌", "Album": "月光练习曲", "AlbumId": 9901, "Artists": ["陈试声"], "IndexNumber": 9, "ParentIndexNumber": 1, "RunTimeTicks": 1980000000}
                          ]
                        }
                        """)
                    }
                }
                return Self.jsonResponse(url: url, body: #"{"Items":[]}"#)
            }
        )

        let payload = try await source.searchServerCatalog(query: "月光练习曲", songLimit: 10, albumLimit: 5)
        XCTAssertEqual(payload.songs.map(\.title), ["试听歌"])
        XCTAssertEqual(payload.albums.count, 1)
        XCTAssertEqual(payload.albums.first?.albumID, "9901")
        XCTAssertEqual(payload.albums.first?.title, "月光练习曲")
        XCTAssertEqual(payload.albums.first?.songCount, 3)

        let fullTracks = try await source.fetchServerAlbumSongs(albumID: "9901")
        XCTAssertEqual(fullTracks.songs.map(\.title), ["晚风里的纸船", "试听歌", "某一首歌"])
        XCTAssertNil(fullTracks.likedOnServer, "this server is not asked about likes")
    }

    // MARK: - 4. Emby 本地已收藏单曲不遮蔽 `/Search/Hints` 在线结果且保留完整远端专辑

    @MainActor
    func testEmbyLocalFavoriteDoesNotShadowOnlineSearchHintsAndPreservesFullRemoteAlbum() async throws {
        let storageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EmbyHintsSearch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let sourceID = "emby-hints-\(UUID().uuidString)"
        let musicSource = MusicSource(
            id: sourceID,
            name: "Online Emby Bridge",
            type: .emby,
            host: "emby-hints.invalid",
            port: 8096,
            isEnabled: true
        )

        let connector = MediaServerSource(
            sourceID: sourceID,
            kind: .emby,
            host: "emby-hints.invalid",
            port: 8096,
            useSsl: false,
            basePath: nil,
            username: "u",
            secret: "p",
            authType: .password,
            requestDataLoader: { request in
                let url = request.url!
                let path = url.path
                let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                func query(_ name: String) -> String? {
                    queryItems.first(where: { $0.name == name })?.value
                }

                if path.hasSuffix("/System/Info/Public") {
                    return Self.jsonResponse(url: url, body: #"{"Id":"srv-hints-1"}"#)
                }
                if path.hasSuffix("/Users/AuthenticateByName") {
                    return Self.jsonResponse(url: url, body: #"{"AccessToken":"tok-h","User":{"Id":"u1"}}"#)
                }
                if path.hasSuffix("/Library/VirtualFolders/Query") {
                    return Self.jsonResponse(url: url, body: #"{"Items":[]}"#)
                }
                if path.hasSuffix("/Users/u1/Views") {
                    return Self.jsonResponse(url: url, body: #"{"Items":[{"Id":"lib-fav","Name":"Favorites","CollectionType":"music"}]}"#)
                }
                if path.hasSuffix("/Users/u1/Items") {
                    // Case-sensitive Emby bridge: only responds to PascalCase `SearchTerm`, and `/Items` only knows the 1 locally favorited track.
                    guard query("SearchTerm") == "陈试声" else {
                        return Self.jsonResponse(url: url, body: #"{"Items":[],"TotalRecordCount":0}"#)
                    }
                    if query("IncludeItemTypes") == "MusicAlbum" {
                        return Self.jsonResponse(url: url, body: #"{"Items":[],"TotalRecordCount":0}"#)
                    }
                    return Self.jsonResponse(url: url, body: """
                    {
                      "Items": [
                        {"Id": "1974443814", "Name": "某首歌", "Album": "暮色航线", "AlbumId": "77001", "Artists": ["陈试声"], "RunTimeTicks": 2690000000}
                      ],
                      "TotalRecordCount": 1
                    }
                    """)
                }
                if path.hasSuffix("/Search/Hints") {
                    guard query("SearchTerm") == "陈试声" else {
                        return Self.jsonResponse(url: url, body: #"{"SearchHints":[]}"#)
                    }
                    return Self.jsonResponse(url: url, body: """
                    {
                      "SearchHints": [
                        {"ItemId": "1974443814", "Name": "某首歌", "Type": "Audio", "Album": "暮色航线", "AlbumId": "77001", "Artists": ["陈试声"], "RunTimeTicks": 2690000000},
                        {"ItemId": "1974443815", "Name": "潮汐练习", "Type": "Audio", "Album": "暮色航线", "AlbumId": "77001", "Artists": ["陈试声"], "RunTimeTicks": 3420000000},
                        {"ItemId": "1974443816", "Name": "河岸灯火", "Type": "Audio", "Album": "暮色航线", "AlbumId": "77001", "Artists": ["陈试声"], "RunTimeTicks": 3150000000},
                        {"ItemId": "77001", "Name": "暮色航线", "Type": "MusicAlbum", "AlbumArtist": "陈试声", "ProductionYear": 2003, "ChildCount": 11, "PrimaryImageTag": "cov77"}
                      ],
                      "TotalRecordCount": 4
                    }
                    """)
                }
                return Self.jsonResponse(url: url, body: #"{"Items":[]}"#)
            }
        )

        // Seed MusicLibrary with ONLY 1 favorited `.flac` song from the 11-track album "暮色航线",
        // while `/Search/Hints` returns the same item without container metadata (defaulting to `.mp3`).
        do {
            let library = MusicLibrary(storageDirectory: storageDir)
            let localFavID = await connector.hash("\(sourceID):/items/1974443814.flac")
            let localFavSong = Song(
                id: localFavID,
                title: "某首歌",
                albumTitle: "暮色航线",
                artistName: "陈试声",
                albumArtistName: "陈试声",
                duration: 269,
                fileFormat: .flac,
                filePath: "/items/1974443814.flac",
                sourceID: sourceID,
                serverCatalogAlbum: ServerCatalogAlbumReference(id: "77001", taggedArtist: "陈试声")
            )
            library.addSongs([localFavSong], affectedSourceIDs: [sourceID])
            await library.waitForPendingIndex()

            let service = ServerSongSearchService(
                debounce: .zero,
                perSourceLimit: 25,
                perSourceAlbumLimit: 8,
                perSourceTimeout: .seconds(5)
            )
            service.search(
                query: "陈试声",
                sources: [musicSource],
                connectorProvider: { _ in connector },
                isLocalSongIndexed: { song in
                    if library.visibleSong(id: song.id) != nil { return true }
                    let targetKey = ServerSearchResultDeduplicator.sourcePathKey(
                        sourceID: song.sourceID,
                        filePath: song.filePath
                    )
                    return library.searchResults(query: song.title, limit: 16).contains { match in
                        ServerSearchResultDeduplicator.sourcePathKey(
                            sourceID: match.song.sourceID,
                            filePath: match.song.filePath
                        ) == targetKey
                    }
                },
                isLocalAlbumIndexed: { candidate in
                    guard let key = ServerSearchResultDeduplicator.normalizedAlbumTitleArtistKey(
                        title: candidate.title,
                        artistName: candidate.artistName
                    ) else { return false }
                    return library.searchAlbums(query: candidate.title, limit: 12).contains { album in
                        guard ServerSearchResultDeduplicator.normalizedAlbumTitleArtistKey(
                            title: album.title,
                            artistName: album.artistName
                        ) == key else { return false }
                        if let remoteCount = candidate.songCount, remoteCount > album.songCount {
                            return false
                        }
                        return true
                    }
                }
            )

            for _ in 0..<100 where !service.hasCompletedQuery || service.isSearching {
                try await Task.sleep(for: .milliseconds(20))
            }

            XCTAssertEqual(service.failedSourceCount, 0)
            XCTAssertEqual(service.hits.map(\.song.title), ["潮汐练习", "河岸灯火"])
            XCTAssertEqual(service.albumHits.map(\.albumID), ["77001"])
            XCTAssertEqual(service.albumHits.first?.songCount, 11)
            service.clear()
        }
        try? await Task.sleep(for: .milliseconds(50))
    }

    // MARK: - 5. OpenSubsonic 在线桥接无 `.view` 后缀、字符串数组 `artists` 与 XML 专辑展开

    func testSubsonicBridgeExtensionlessSearch3StringArtistsAndXMLAlbumFetch() async throws {
        let host = "subsonic-bridge-\(UUID().uuidString.lowercased()).local"
        BridgeSubsonicURLProtocol.register(host: host) { request in
            let url = request.url!
            let path = url.path
            if path.hasSuffix("/ping.view") {
                return (200, Data(#"{"subsonic-response":{"status":"ok","type":"octo-fiesta","openSubsonic":true}}"#.utf8))
            }
            if path.hasSuffix("/search3.view") {
                // Simulate proxy forwarding `.view` to empty local Navidrome (`searchResult3: ""`).
                return (200, Data(#"{"subsonic-response":{"status":"ok","searchResult3":""}}"#.utf8))
            }
            if path.hasSuffix("/rest/search3") {
                let body = """
                {
                  "subsonic-response": {
                    "status": "ok",
                    "searchResult3": {
                      "albums": [
                        {"id": "netease/alb-77", "name": "暮色航线", "artists": ["陈试声"], "songCount": 11, "year": 2003, "created": 1715000000}
                      ],
                      "songs": [
                        {"id": "netease/1974443815", "title": 1989, "album": "暮色航线", "albumId": "netease/alb-77", "artists": ["陈试声"], "duration": 234.6, "suffix": "flac", "created": 1715000000}
                      ]
                    }
                  }
                }
                """
                return (200, Data(body.utf8))
            }
            if path.hasSuffix("/getAlbum.view") {
                return (404, Data("Not Found".utf8))
            }
            if path.hasSuffix("/rest/getAlbum") {
                let xml = """
                <?xml version="1.0" encoding="UTF-8"?>
                <subsonic-response status="ok" version="1.16.1">
                  <album id="netease/alb-77" name="暮色航线" artist="陈试声" songCount="2">
                    <song id="netease/1974443814" title="某首歌" album="暮色航线" albumId="netease/alb-77" artist="陈试声" track="3" discNumber="1" duration="269" suffix="flac" starred="2026-01-01T00:00:00Z"/>
                    <song id="netease/1974443815" title="1989" album="暮色航线" albumId="netease/alb-77" artist="陈试声" track="4" discNumber="1" duration="235" suffix="flac"/>
                  </album>
                </subsonic-response>
                """
                return (200, Data(xml.utf8))
            }
            return (200, Data(#"{"subsonic-response":{"status":"ok"}}"#.utf8))
        }
        defer { BridgeSubsonicURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BridgeSubsonicURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let connector = SubsonicSource(
            sourceID: "sub-bridge-1",
            sourceType: .subsonic,
            host: host,
            port: 4533,
            useSsl: false,
            basePath: nil,
            username: "u",
            password: "p",
            session: session,
            albumCatalogStore: nil
        )

        let payload = try await connector.searchServerCatalog(query: "陈试声", songLimit: 10, albumLimit: 5)
        XCTAssertEqual(payload.songs.count, 1)
        XCTAssertEqual(payload.songs.first?.title, "1989")
        XCTAssertEqual(payload.songs.first?.artistName, "陈试声")
        XCTAssertEqual(payload.songs.first?.serverCatalogAlbum?.id, "netease/alb-77")
        XCTAssertEqual(SubsonicStreamResolver.songID(from: payload.songs.first?.filePath ?? ""), "netease/1974443815")
        XCTAssertEqual(payload.albums.map(\.albumID), ["netease/alb-77"])
        XCTAssertEqual(payload.albums.first?.songCount, 11)

        let fullAlbum = try await connector.fetchServerAlbumSongs(albumID: "netease/alb-77")
        XCTAssertEqual(fullAlbum.songs.map(\.title), ["某首歌", "1989"])
        XCTAssertEqual(fullAlbum.likedOnServer, [fullAlbum.songs[0].id])
    }

    // MARK: - 6. SYQ 真机实网全链路验收（按环境变量显式开启，常规回归自动跳过）

    @MainActor
    func testLiveSYQRealServersSearchPlayAndFullAlbumCompletion() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["PRIMUSE_RUN_SYQ_LIVE_E2E"] == "1", "Opt-in physical SYQ live server E2E test")

        let services = AppServices.shared
        let defaults = UserDefaults.standard
        let savedEnabled = defaults.object(forKey: ServerSearchFeatureSettings.enabledKey)
        let savedOverrides = defaults.object(forKey: ServerSearchFeatureSettings.sourceOverridesKey)
        let player = services.playerService

        defer {
            player.pause()
            if let savedEnabled {
                defaults.set(savedEnabled, forKey: ServerSearchFeatureSettings.enabledKey)
            } else {
                defaults.removeObject(forKey: ServerSearchFeatureSettings.enabledKey)
            }
            if let savedOverrides {
                defaults.set(savedOverrides, forKey: ServerSearchFeatureSettings.sourceOverridesKey)
            } else {
                defaults.removeObject(forKey: ServerSearchFeatureSettings.sourceOverridesKey)
            }
        }

        // Wait for SourcesStore & MusicLibrary startup on physical device.
        for _ in 0..<150 where services.sourcesStore.sources.isEmpty {
            try await Task.sleep(for: .milliseconds(100))
        }
        let allSources = services.sourcesStore.sources.filter { !$0.isDeleted && $0.isEnabled }
        plog("[SYQ-LIVE] Loaded \(allSources.count) enabled sources on device")
        XCTAssertFalse(allSources.isEmpty, "Expected configured sources on SYQ")

        // 1. Live OpenSubsonic / Navidrome online source (`music.wenjian.de` on SYQ)
        let wenjian = allSources.first(where: { ($0.host ?? "").contains("wenjian") })
            ?? allSources.first(where: { ServerSearchAvailabilityPolicy.supportsServerSearch($0.type) })
        let primarySource = try XCTUnwrap(wenjian, "No searchable server source found on SYQ")
        plog("[SYQ-LIVE] Primary live source: name=\(primarySource.name) type=\(primarySource.type.rawValue) host=\(primarySource.host ?? "?")")

        let resolvedPrimary = await services.sourceManager.connectorForDirectoryBrowsing(fallback: primarySource)
        let rawSearchConnector = try XCTUnwrap(
            resolvedPrimary.connector as? any ServerAlbumSearchingConnector,
            "Expected primary source connector to support ServerAlbumSearchingConnector"
        )
        let rawT0 = ContinuousClock.now
        let rawWenjianPayload = try await rawSearchConnector.searchServerCatalog(query: "周杰伦", songLimit: 25, albumLimit: 8)
        let rawDt = rawT0.duration(to: .now)
        let rawMs = Int(rawDt.components.seconds * 1000 + rawDt.components.attoseconds / 1_000_000_000_000_000)
        let alreadyIndexedCount = rawWenjianPayload.songs.filter { services.musicLibrary.visibleSong(id: $0.id) != nil }.count
        plog("[SYQ-LIVE] Raw server search on '\(primarySource.name)' for '周杰伦' took \(rawMs)ms: rawSongs=\(rawWenjianPayload.songs.count) (alreadyIn879kLibrary=\(alreadyIndexedCount)) rawAlbums=\(rawWenjianPayload.albums.count) sampleSongs=\(rawWenjianPayload.songs.prefix(3).map(\.title))")
        XCTAssertFalse(rawWenjianPayload.songs.isEmpty, "Expected live OpenSubsonic server '\(primarySource.name)' to return tracks")

        // Verify O(1) deduplication speed against SYQ's real 879k MusicLibrary (< 2s end-to-end including network),
        // AND verify atypical partial-collection user scenario (only 1 track favorited locally, remaining 24 unindexed).
        let searchService = ServerSongSearchService(
            debounce: .zero,
            perSourceLimit: 25,
            perSourceAlbumLimit: 8,
            perSourceTimeout: ServerSearchAvailabilityPolicy.perSourceTimeout
        )
        let realLibT0 = ContinuousClock.now
        let perSourceOverride = ServerSearchFeatureSettings.updatedOverrides(setting: true, for: primarySource.id, in: "")
        searchService.search(
            query: "周杰伦",
            sources: [primarySource],
            disabledSourceIDs: services.musicLibrary.disabledSourceIDs,
            featureEnabled: false,
            sourceOverridesRawValue: perSourceOverride,
            library: services.musicLibrary,
            sourceManager: services.sourceManager
        )
        for _ in 0..<200 where !searchService.hasCompletedQuery || searchService.isSearching {
            try await Task.sleep(for: .milliseconds(25))
        }
        let realLibDt = realLibT0.duration(to: .now)
        let realLibMs = Int(realLibDt.components.seconds * 1000 + realLibDt.components.attoseconds / 1_000_000_000_000_000)
        plog("[SYQ-LIVE] Full 879k library deduplicated search finished in \(realLibMs)ms: unindexedHits=\(searchService.hits.count) unindexedOrIncompleteAlbums=\(searchService.albumHits.count) failed=\(searchService.failedSourceCount)")
        XCTAssertEqual(searchService.failedSourceCount, 0)

        // Simulate atypical online-bridge user who only favorited the first song locally while the rest of the server catalog is unindexed.
        let favoritedOnlyID = rawWenjianPayload.songs.first?.id
        let bridgeT0 = ContinuousClock.now
        searchService.search(
            query: "周杰伦",
            sources: [primarySource],
            connectorProvider: { _ in rawSearchConnector },
            isLocalSongIndexed: { $0.id == favoritedOnlyID },
            isLocalAlbumIndexed: { candidate in
                // Local only has 1 track of the album, whereas remote album has full tracklist (> 1).
                guard let remoteCount = candidate.songCount else { return false }
                return remoteCount <= 1
            }
        )
        for _ in 0..<200 where !searchService.hasCompletedQuery || searchService.isSearching {
            try await Task.sleep(for: .milliseconds(25))
        }
        let bridgeDt = bridgeT0.duration(to: .now)
        let searchElapsedMs = Int(bridgeDt.components.seconds * 1000 + bridgeDt.components.attoseconds / 1_000_000_000_000_000)
        plog("[SYQ-LIVE] Online-bridge partial-favorites search finished in \(searchElapsedMs)ms: unindexedHits=\(searchService.hits.count) fullServerAlbums=\(searchService.albumHits.count)")
        XCTAssertGreaterThan(searchService.hits.count, 0, "Expected unindexed online hits beyond the 1 favorited track")

        let chosenHit = try XCTUnwrap(
            searchService.hits.first(where: { ServerCatalogAlbumIdentity.serverAlbumID(for: $0.song) != nil })
                ?? searchService.hits.first
        )
        // Strip local cache lookup by creating a transient unindexed copy if SYQ already cached this track ID earlier,
        // or play the real live hit directly through SYQ's AudioPlayerService.
        plog("[SYQ-LIVE] Playing live server search hit: title='\(chosenHit.song.title)' artist='\(chosenHit.song.artistName ?? "")' album='\(chosenHit.song.albumTitle ?? "")' format=\(chosenHit.song.fileFormat.rawValue) isExternal=\(chosenHit.song.isExternal == true) path=\(chosenHit.song.filePath)")

        let playStart = ContinuousClock.now
        await player.play(queue: [chosenHit.song], startingAt: 0, startsAtChosenSong: true)
        var progressed = false
        for _ in 0..<240 {
            if player.currentSong?.id == chosenHit.song.id, player.isPlaying, player.currentTime > 0.25 {
                progressed = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let playDt = playStart.duration(to: .now)
        let playStartupMs = Int(playDt.components.seconds * 1000 + playDt.components.attoseconds / 1_000_000_000_000_000)
        plog("[SYQ-LIVE] Playback startup result: progressed=\(progressed) startupMs=\(playStartupMs) currentTime=\(String(format: "%.2f", player.currentTime)) isPlaying=\(player.isPlaying)")
        player.pause()
        XCTAssertTrue(progressed, "Expected live server search track '\(chosenHit.song.title)' to start playing on SYQ")

        // Verify clicking Album from Now Playing loads the FULL server album tracks even when local only has 1 favorited song!
        let serverAlbumID = try XCTUnwrap(
            ServerCatalogAlbumIdentity.serverAlbumID(for: chosenHit.song) ?? searchService.albumHits.first?.albumID,
            "Expected serverAlbumID on chosen hit or album hit"
        )
        let remoteCatalogAlbum = Album(
            id: ServerCatalogAlbumIdentity.albumID(sourceID: primarySource.id, serverAlbumID: serverAlbumID),
            title: chosenHit.song.albumTitle ?? "Server Album",
            artistName: chosenHit.song.artistName,
            sourceID: primarySource.id
        )
        let remoteCompletion = await ServerAlbumCompletionService.loadAlbumCompletion(
            album: remoteCatalogAlbum,
            librarySongs: [],
            currentPlayingSong: chosenHit.song,
            library: services.musicLibrary,
            sources: allSources,
            sourceManager: services.sourceManager
        )
        let fullRemoteTracks = remoteCompletion.completion?.songs ?? []
        plog("[SYQ-LIVE] Remote catalog album jump '\(remoteCatalogAlbum.title)' (serverAlbumID=\(serverAlbumID)): loaded \(fullRemoteTracks.count) full server tracks: \(fullRemoteTracks.prefix(5).map(\.title))")
        XCTAssertFalse(fullRemoteTracks.isEmpty, "Expected jumping to server catalog album to load full remote tracks")

        if fullRemoteTracks.count > 1 {
            // 1a) Split/partial local album view in SYQ's real 879k library -> completes to all 66 server tracks!
            let splitLocalAlbum = Album(
                id: "split-local-\(serverAlbumID)",
                title: remoteCatalogAlbum.title,
                artistName: remoteCatalogAlbum.artistName,
                songCount: 1,
                sourceID: primarySource.id
            )
            let splitCompletion = await ServerAlbumCompletionService.loadAlbumCompletion(
                album: splitLocalAlbum,
                librarySongs: [fullRemoteTracks[0]],
                currentPlayingSong: fullRemoteTracks[0],
                library: services.musicLibrary,
                sources: allSources,
                sourceManager: services.sourceManager
            )
            let splitMerged = splitCompletion.completion?.songs ?? []
            plog("[SYQ-LIVE] Split-album completion against 879k library (1 visible track -> full server album): mergedTracks=\(splitMerged.count)")
            XCTAssertEqual(splitMerged.count, fullRemoteTracks.count)

            // 1b) Truly unindexed online-bridge user (isolated 1-song MusicLibrary -> 1 local + (N-1) catalogOnly remote tracks!)
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("SYQPartialFav-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            do {
                let singleFavLibrary = MusicLibrary(storageDirectory: tempDir)
                singleFavLibrary.addSongs([fullRemoteTracks[0]], affectedSourceIDs: [primarySource.id])
                await singleFavLibrary.waitForPendingIndex()

                let partialCompletion = await ServerAlbumCompletionService.loadAlbumCompletion(
                    album: splitLocalAlbum,
                    librarySongs: [fullRemoteTracks[0]],
                    currentPlayingSong: fullRemoteTracks[0],
                    library: singleFavLibrary,
                    sources: allSources,
                    sourceManager: services.sourceManager
                )
                let mergedTracks = partialCompletion.completion?.songs ?? []
                let catalogOnly = partialCompletion.completion?.catalogOnlySongIDs.count ?? 0
                plog("[SYQ-LIVE] Partial-favorite album completion (1 local favorite -> full server album): mergedTracks=\(mergedTracks.count) catalogOnly=\(catalogOnly)")
                XCTAssertEqual(mergedTracks.count, fullRemoteTracks.count)
                XCTAssertEqual(catalogOnly, fullRemoteTracks.count - 1)
            }
            try? await Task.sleep(for: .milliseconds(50))
        }

        // 2. Live LAN MediaServerSource (.emby mode -> 192.168.0.2:8097) searched through real 879k MusicLibrary!
        if let qaHost = env["PRIMUSE_QA_MEDIASERVER_HOST"],
           let qaPort = env["PRIMUSE_QA_MEDIASERVER_PORT"].flatMap(Int.init),
           let qaUser = env["PRIMUSE_QA_MEDIASERVER_USER"],
           let qaPass = env["PRIMUSE_QA_MEDIASERVER_PASS"],
           !qaHost.isEmpty {
            let embySourceModel = MusicSource(
                id: "qa-live-emby-8097",
                name: "QA Live Emby",
                type: .emby,
                host: qaHost,
                port: qaPort,
                useSsl: false,
                username: qaUser,
                isEnabled: true
            )
            let embyCompat = MediaServerSource(
                sourceID: embySourceModel.id,
                kind: .emby,
                host: qaHost,
                port: qaPort,
                useSsl: false,
                basePath: nil,
                username: qaUser,
                secret: qaPass,
                authType: .password
            )
            let embyService = ServerSongSearchService(
                debounce: .zero,
                perSourceLimit: 15,
                perSourceAlbumLimit: 5,
                perSourceTimeout: ServerSearchAvailabilityPolicy.perSourceTimeout
            )
            let embyT0 = ContinuousClock.now
            embyService.search(
                query: "787",
                sources: [embySourceModel],
                connectorProvider: { _ in embyCompat },
                isLocalSongIndexed: { song in
                    if services.musicLibrary.visibleSong(id: song.id) != nil { return true }
                    return ServerSearchResultDeduplicator.alternateServerSongIDs(for: song).contains {
                        services.musicLibrary.visibleSong(id: $0) != nil
                    }
                }
            )
            for _ in 0..<200 where !embyService.hasCompletedQuery || embyService.isSearching {
                try await Task.sleep(for: .milliseconds(25))
            }
            let embyDt = embyT0.duration(to: .now)
            let embyMs = Int(embyDt.components.seconds * 1000 + embyDt.components.attoseconds / 1_000_000_000_000_000)
            plog("[SYQ-LIVE] Live LAN Emby-mode search against 879k library (\(qaHost):\(qaPort)) finished in \(embyMs)ms: unindexedHits=\(embyService.hits.count) failed=\(embyService.failedSourceCount) firstTitle='\(embyService.hits.first?.song.title ?? "nil")'")
            XCTAssertGreaterThan(embyService.hits.count, 0, "Expected live LAN Emby-mode search on SYQ to return unindexed server tracks")
        }
    }
}

private final class BridgeSubsonicURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (Int, Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

    static func register(host: String, handler: @escaping Handler) {
        lock.lock()
        handlers[host.lowercased()] = handler
        lock.unlock()
    }

    static func unregister(host: String) {
        lock.lock()
        handlers.removeValue(forKey: host.lowercased())
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host?.lowercased() else { return false }
        lock.lock()
        let hit = handlers[host] != nil
        lock.unlock()
        return hit
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host?.lowercased() else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.lock.lock()
        let handler = Self.handlers[host]
        Self.lock.unlock()
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let (status, data) = handler(request)
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
