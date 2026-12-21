import Foundation
import Testing
@testable import PrimuseKit

@Suite("Audiobookshelf catalogue paging")
struct AudiobookshelfCatalogPagingTests {
    typealias Paging = AudiobookshelfCatalogPaging

    @Test("Offsets run through the libraries back to back and skip empty ones")
    func positions() {
        let counts = [3, 0, 2]
        #expect(Paging.position(of: 0, libraryItemCounts: counts)
            == .init(libraryIndex: 0, localOffset: 0, remainingInLibrary: 3))
        #expect(Paging.position(of: 2, libraryItemCounts: counts)
            == .init(libraryIndex: 0, localOffset: 2, remainingInLibrary: 1))
        #expect(Paging.position(of: 3, libraryItemCounts: counts)
            == .init(libraryIndex: 2, localOffset: 0, remainingInLibrary: 2))
        #expect(Paging.position(of: 4, libraryItemCounts: counts)
            == .init(libraryIndex: 2, localOffset: 1, remainingInLibrary: 1))
        #expect(Paging.position(of: 5, libraryItemCounts: counts) == nil)
        #expect(Paging.position(of: -1, libraryItemCounts: counts) == nil)
        #expect(Paging.position(of: 0, libraryItemCounts: []) == nil)
        #expect(Paging.totalItems(counts) == 5)
        #expect(Paging.blockIndex(forLocalOffset: 499, blockSize: 500) == 0)
        #expect(Paging.blockIndex(forLocalOffset: 500, blockSize: 500) == 1)
    }

    @Test("A page takes items until their songs reach the target, at least one, never more than allowed")
    func pageWidth() {
        // 每条报的首数加到 2000 就停;再加一条会超过就不加。
        #expect(Paging.itemCount(reportedSongCounts: [500, 500, 500, 600], isFirstPage: false,
                                 songTarget: 2_000, maximumItems: 500) == 3)
        #expect(Paging.itemCount(reportedSongCounts: [1_000, 1_000, 5], isFirstPage: false,
                                 songTarget: 2_000, maximumItems: 500) == 2)
        // 单独一条就超过:一页只有它。
        #expect(Paging.itemCount(reportedSongCounts: [9_000, 1], isFirstPage: false,
                                 songTarget: 2_000, maximumItems: 500) == 1)
        #expect(Paging.itemCount(reportedSongCounts: [10, 9_000], isFirstPage: false,
                                 songTarget: 2_000, maximumItems: 500) == 1)
        // 报不出数的按一整页算。
        #expect(Paging.itemCount(reportedSongCounts: [nil, 1, 1], isFirstPage: false,
                                 songTarget: 2_000, maximumItems: 500) == 1)
        #expect(Paging.itemCount(reportedSongCounts: [1, nil, 1], isFirstPage: false,
                                 songTarget: 2_000, maximumItems: 500) == 1)
        // 很多小书:被条目上限截住。
        #expect(Paging.itemCount(reportedSongCounts: Array(repeating: 1, count: 800), isFirstPage: false,
                                 songTarget: 2_000, maximumItems: 500) == 500)
        #expect(Paging.itemCount(reportedSongCounts: [1, 1, 1], isFirstPage: false,
                                 songTarget: 2_000, maximumItems: 2) == 2)
        // 没有文件的条目也占偏移。
        #expect(Paging.itemCount(reportedSongCounts: [0, 0, 0], isFirstPage: false,
                                 songTarget: 2_000, maximumItems: 500) == 3)
        // 首页固定一条。
        #expect(Paging.itemCount(reportedSongCounts: [1, 1, 1], isFirstPage: true,
                                 songTarget: 2_000, maximumItems: 500) == 1)
        #expect(Paging.itemCount(reportedSongCounts: [], isFirstPage: false,
                                 songTarget: 2_000, maximumItems: 500) == 0)
    }

    @Test("The next offset ends exactly at the last item")
    func nextOffsets() {
        #expect(Paging.nextOffset(after: 0, itemCount: 1, totalItems: 5) == 1)
        #expect(Paging.nextOffset(after: 3, itemCount: 2, totalItems: 5) == nil)
        #expect(Paging.nextOffset(after: 3, itemCount: 1, totalItems: 5) == 4)
    }

    @Test("The revision follows items, not episodes")
    func revision() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let pods = Paging.LibraryMarker(id: "b", itemCount: 10, newestItemID: "li_9", newestAddedAt: date)
        let books = Paging.LibraryMarker(id: "a", itemCount: 3, newestItemID: "li_2", newestAddedAt: nil)
        let base = Paging.revision([pods, books])
        #expect(base == Paging.revision([books, pods]), "library order does not matter")
        #expect(base.hasPrefix("abs-catalog-v1|a=3@li_2:-|b=10@li_9:"))
        let added = Paging.LibraryMarker(id: "b", itemCount: 11, newestItemID: "li_10", newestAddedAt: date.addingTimeInterval(60))
        #expect(Paging.revision([added, books]) != base)
        let swapped = Paging.LibraryMarker(id: "b", itemCount: 10, newestItemID: "li_10", newestAddedAt: date.addingTimeInterval(60))
        #expect(Paging.revision([swapped, books]) != base, "one removed and one added changes the newest item")
        #expect(!Paging.revision([]).isEmpty)
    }

    @Test("The expected song count needs every library")
    func expectedSongs() {
        #expect(Paging.expectedSongCount(audioTrackCounts: [10, 5]) == 15)
        #expect(Paging.expectedSongCount(audioTrackCounts: []) == 0)
        #expect(Paging.expectedSongCount(audioTrackCounts: [10, nil]) == nil)
        #expect(Paging.expectedSongCount(audioTrackCounts: [-1]) == nil)
    }

    // MARK: - Recent items

    private static func podcast(_ id: String, episodes: Int) -> AudiobookshelfCatalogItem {
        let rows = (0..<episodes).map { index -> [String: Any] in
            ["id": "\(id)-e\(index)", "index": index,
             "audioFile": ["ino": "\(id)-\(index)", "duration": 60.0, "metadata": ["filename": "\(index).mp3", "ext": ".mp3"]]]
        }
        let json: [String: Any] = ["id": id, "libraryId": "pods", "mediaType": "podcast",
                                   "media": ["metadata": ["title": id], "episodes": rows]]
        return AudiobookshelfCatalogItem(json: json)!
    }

    @Test("Recently used items are kept under both caps and the newest always stays")
    func recentItems() {
        var cache = AudiobookshelfRecentItems(maximumItems: 2, maximumTracks: 10)
        cache.insert(Self.podcast("a", episodes: 3))
        cache.insert(Self.podcast("b", episodes: 3))
        #expect(cache.item(for: "a") != nil, "touching a makes b the oldest")
        cache.insert(Self.podcast("c", episodes: 3))
        #expect(cache.count == 2)
        #expect(cache.item(for: "b") == nil)
        #expect(cache.item(for: "a") != nil)
        #expect(cache.retainedTrackCount == 6)
        cache.insert(Self.podcast("big", episodes: 50))
        #expect(cache.count == 1, "one item over the track cap pushes the rest out but stays itself")
        #expect(cache.item(for: "big") != nil)
        cache.remove(id: "big")
        #expect(cache.count == 0)
        #expect(cache.retainedTrackCount == 0)
        cache.insert(Self.podcast("a", episodes: 1))
        cache.insert(Self.podcast("a", episodes: 2))
        #expect(cache.count == 1)
        #expect(cache.retainedTrackCount == 2, "replacing an item does not count it twice")
        cache.removeAll()
        #expect(cache.count == 0)
    }

    // MARK: - Client

    private static func response(_ url: URL, status: Int = 200, json: Any) throws -> (Data, URLResponse) {
        (try JSONSerialization.data(withJSONObject: json),
         HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    private static func client(_ answer: @escaping @Sendable (URLRequest) throws -> (Data, URLResponse)) -> AudiobookshelfServiceClient {
        let transport = AudiobookshelfRequestTransport(data: { try answer($0) }, download: { _ in throw URLError(.unsupportedURL) })
        return AudiobookshelfServiceClient(sourceID: UUID().uuidString, host: "books.invalid",
            port: nil, useSSL: true, basePath: nil, username: "", secret: "fixture", authType: .apiKey, transport: transport)
    }

    private static func query(_ request: URLRequest) -> [String: String] {
        let items = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
    }

    @Test("Versioned legacy books above the delta budget seed signatures without a detail walk")
    func legacyBooks() async throws {
        let client = Self.client { request in
            let url = try #require(request.url)
            #expect(url.path == "/api/libraries/lib/items")
            let rows = (0..<51).map { i -> [String: Any] in
                ["id": "b\(i)", "libraryId": "lib", "updatedAt": 1_700_000_000_000, "mediaType": "book",
                 "media": ["numTracks": 100, "metadata": ["title": "Book \(i)"]] as [String: Any]]
            }
            return try Self.response(url, json: ["results": rows, "total": rows.count] as [String: Any])
        }
        let library = AudiobookshelfLibrary(id: "lib", name: "Books", mediaType: .book)
        let delta = try await client.catalogDelta(libraries: [library], localCount: 5100, legacyTitle: { "Book \($0 / 100)" }) { i in
            ("/audiobookshelf/items/b\(i / 100)/files/\(i).mp3", "audiobookshelf:1700000000000:\(i)")
        }
        #expect(delta.replacements.isEmpty)
        #expect(delta.affectedItems.isEmpty)
        #expect(delta.trackCount == 5100)
        let upgraded = try delta.upgradedSignatures(for: ["b0", "b50", "removed"])
        #expect(upgraded.count == 2)
        #expect(upgraded["b0"]?.hasPrefix("abs2-") == true)
        #expect(upgraded["b50"] != upgraded["b0"])
    }

    @Test("Legacy migration rejects mixed timestamps, changed titles, counts and forced items")
    func unsafeLegacyBooks() async throws {
        let client = Self.client { request in
            let url = try #require(request.url)
            let expanded = url.path == "/api/items/batch/get"
            let rows = (0..<6).map { i -> [String: Any] in
                var media: [String: Any] = ["metadata": ["title": "Book"], "numTracks": 2]
                if expanded { media["audioFiles"] = [["ino": "a"], ["ino": "b"]] }
                return ["id": "b\(i)", "libraryId": "lib", "updatedAt": 1_700_000_000_000,
                        "mediaType": "book", "media": media]
            }
            if expanded { return try Self.response(url, json: ["libraryItems": rows]) }
            return try Self.response(url, json: ["results": rows, "total": rows.count] as [String: Any])
        }
        let library = AudiobookshelfLibrary(id: "lib", name: "Books", mediaType: .book)
        let delta = try await client.catalogDelta(libraries: [library], localCount: 11, forced: ["b1"],
                                                  legacyTitle: { $0 / 2 == 2 ? "Old" : "Book" }) { i in
            let revision = i == 6 ? "audiobookshelf:1699999999000:10" : i == 8 ? "bad:1700000000000:10" : "audiobookshelf:1700000000000:10"
            return ("/audiobookshelf/items/b\(i / 2)/files/\(i).mp3", revision)
        }
        #expect(delta.affectedItems == ["b1", "b2", "b3", "b4", "b5"])
        #expect(delta.trackCount == 12)
        #expect(try delta.upgradedSignatures(for: ["b0", "b1"]).count == 1)
    }

    @Test("Library scans recover an expired legacy token or JWT without changing authentication mode",
          arguments: [false, true])
    func expiredLibrarySession(jwt: Bool) async throws {
        actor Server {
            var paths: [String] = []

            func respond(_ request: URLRequest, jwt: Bool) throws -> (Data, URLResponse) {
                let url = try #require(request.url)
                paths.append(url.path)
                let authorization = request.value(forHTTPHeaderField: "Authorization")
                if url.path == "/api/libraries" {
                    if authorization == "Bearer expired" {
                        return try AudiobookshelfCatalogPagingTests.response(url, status: 401, json: [:])
                    }
                    #expect(authorization == "Bearer renewed")
                    return try AudiobookshelfCatalogPagingTests.response(url, json: [
                        "libraries": [["id": "shows", "name": "Programs", "mediaType": "podcast"]]
                    ])
                }
                #expect(request.httpMethod == "POST")
                #expect(request.value(forHTTPHeaderField: "x-return-tokens") == "true")
                #expect(authorization == nil)
                if url.path == "/auth/refresh" {
                    #expect(request.value(forHTTPHeaderField: "x-refresh-token") == "refresh")
                    return try AudiobookshelfCatalogPagingTests.response(url, json: ["accessToken": "renewed"])
                }
                #expect(url.path == "/login")
                let user = jwt ? ["accessToken": "expired", "refreshToken": "refresh", "token": "legacy"]
                               : ["token": paths.count == 1 ? "expired" : "renewed"]
                return try AudiobookshelfCatalogPagingTests.response(url, json: ["user": user])
            }
        }
        let server = Server()
        let transport = AudiobookshelfRequestTransport(
            data: { try await server.respond($0, jwt: jwt) }, download: { _ in throw URLError(.unsupportedURL) }
        )
        let client = AudiobookshelfServiceClient(sourceID: UUID().uuidString, host: "books.invalid",
            port: nil, useSSL: true, basePath: nil, username: "reader", secret: "fixture", authType: .password, transport: transport)
        let libraries = try await client.libraries()
        #expect(libraries.first?.mediaType == .podcast)
        let paths = await server.paths
        #expect(paths == ["/login", "/api/libraries", jwt ? "/auth/refresh" : "/login", "/api/libraries"])
    }

    @Test("The probe asks for the newest item and keeps a missing total as unknown")
    func probe() async throws {
        let client = Self.client { request in
            let url = try #require(request.url)
            let query = Self.query(request)
            #expect(query["desc"] == "1")
            #expect(query["sort"] == "addedAt")
            #expect(query["limit"] == "1")
            #expect(query["minified"] == "1")
            if url.path.contains("/legacy/") {
                return try Self.response(url, json: ["results": []])
            }
            return try Self.response(url, json: ["results": [["id": "li_new", "addedAt": 1_700_000_000_000]], "total": 42])
        }
        let probe = try await client.libraryProbe(libraryID: "pods")
        #expect(probe.total == 42)
        #expect(probe.newestItemID == "li_new")
        #expect(probe.newestAddedAt == Date(timeIntervalSince1970: 1_700_000_000))
        let legacy = try await client.libraryProbe(libraryID: "legacy")
        #expect(legacy.total == nil)
        #expect(legacy.newestItemID == nil)
    }

    @Test("A block of the minified list carries ids and the songs each row will become")
    func block() async throws {
        let client = Self.client { request in
            let url = try #require(request.url)
            let query = Self.query(request)
            #expect(query["page"] == "3")
            #expect(query["limit"] == "100")
            #expect(query["minified"] == "1")
            #expect(query["desc"] == nil)
            return try Self.response(url, json: ["total": 302, "results": [
                ["id": "pod", "mediaType": "podcast", "media": ["metadata": ["title": "P"], "numEpisodes": 1_200]],
                ["id": "pod0", "mediaType": "podcast", "media": ["metadata": ["title": "Q"]]],
                ["id": "book", "mediaType": "book", "media": ["metadata": ["title": "B"], "numTracks": 3, "numAudioFiles": 5]],
                ["id": "old", "mediaType": "book", "media": ["metadata": ["title": "O"], "numAudioFiles": 4]],
            ]])
        }
        let block = try await client.libraryItemBlock(libraryID: "lib", blockIndex: 3, blockSize: 100)
        #expect(block.total == 302)
        #expect(block.rows.map(\.id) == ["pod", "pod0", "book", "old"])
        #expect(block.rows.map(\.reportedSongCount) == [1_200, nil, 3, 4])
        await #expect(throws: AudiobookshelfServiceError.self) {
            _ = try await client.libraryItemBlock(libraryID: "lib", blockIndex: 0, blockSize: 501)
        }
    }

    @Test("Library statistics give the audio count, and any refusal means unknown")
    func audioTrackCount() async throws {
        let client = Self.client { request in
            let url = try #require(request.url)
            switch url.path {
            case "/api/libraries/pods/stats": return try Self.response(url, json: ["totalItems": 2, "numAudioTracks": 812])
            case "/api/libraries/locked/stats": return try Self.response(url, status: 403, json: [:])
            case "/api/libraries/old/stats": return try Self.response(url, status: 404, json: [:])
            default: return try Self.response(url, json: ["totalItems": 2])
            }
        }
        #expect(await client.libraryAudioTrackCount(libraryID: "pods") == 812)
        #expect(await client.libraryAudioTrackCount(libraryID: "locked") == nil)
        #expect(await client.libraryAudioTrackCount(libraryID: "old") == nil)
        #expect(await client.libraryAudioTrackCount(libraryID: "partial") == nil)
    }

    @Test("Expanding reports how many rows did not come back")
    func expansion() async throws {
        let client = Self.client { request in
            let url = try #require(request.url)
            if url.path.hasSuffix("/items/batch/get") {
                return try Self.response(url, json: ["libraryItems": [
                    ["id": "a", "mediaType": "book",
                     "media": ["metadata": ["title": "a"],
                               "audioFiles": [["ino": "1", "duration": 1.0, "metadata": ["filename": "1.mp3", "ext": ".mp3"]]]]],
                ]])
            }
            throw URLError(.timedOut)
        }
        let result = try await client.expandedCatalogItems(ids: ["a", "b"])
        #expect(Set(result.items.keys) == ["a"])
        #expect(result.missingCount == 1)
        let empty = try await client.expandedCatalogItems(ids: [])
        #expect(empty.items.isEmpty && empty.missingCount == 0)
    }

    @Test("Only a full episode list can replace an existing show", arguments: [true, false])
    func partialEpisodePayload(detailIsComplete: Bool) async throws {
        let client = Self.client { request in
            let url = try #require(request.url)
            let first: [String: Any] = ["id": "e1", "audioFile": ["ino": 7]]
            let second: [String: Any] = ["id": "e2", "audioFile": ["ino": "8"]]
            let partial: [String: Any] = ["id": "show", "media": ["episodes": [first]]]
            switch url.path {
            case "/api/libraries/pod/items":
                let row: [String: Any] = ["id": "show", "media": ["numEpisodes": "2", "episodes": [first]]]
                return try Self.response(url, json: ["results": [row]])
            case "/api/items/batch/get":
                return try Self.response(url, json: ["libraryItems": [partial]])
            case "/api/items/show":
                #expect(Self.query(request)["expanded"] == "1")
                let rows = detailIsComplete ? [first, second] : [first, ["id": "e2"]]
                return try Self.response(url, json: ["id": "show", "media": ["episodes": rows]] as [String: Any])
            default: throw URLError(.unsupportedURL)
            }
        }
        let page = try await client.libraryItemsPage(libraryID: "pod", page: 0)
        #expect(page.total == nil)
        #expect(page.unexpandedItemCount == (detailIsComplete ? 0 : 1))
        if detailIsComplete {
            let show = try #require(page.items.first)
            #expect(show.mediaType == .podcast)
            #expect(show.makeSongs(sourceID: "abs").map(\.filePath) == [
                "/audiobookshelf/items/show/episodes/e1.bin", "/audiobookshelf/items/show/episodes/e2.bin"
            ])
        } else {
            #expect(page.items.isEmpty)
        }
    }

    @Test("A restricted statistics endpoint does not hide a readable library or mask expired credentials")
    func restrictedPodcastStatistics() async throws {
        let client = Self.client { request in
            let url = try #require(request.url)
            switch url.path {
            case "/api/libraries/locked/stats": return try Self.response(url, status: 403, json: [:])
            case "/api/libraries/locked/items": return try Self.response(url, json: ["total": 7])
            case "/api/libraries/expired/stats": return try Self.response(url, status: 401, json: [:])
            default: throw URLError(.unsupportedURL)
            }
        }
        let snapshot = try await client.catalogSnapshot(libraries: [.init(id: "locked", name: "Shows", mediaType: .podcast)])
        #expect(snapshot.itemCount == 7)
        await #expect(throws: AudiobookshelfServiceError.authenticationFailed) {
            _ = try await client.catalogSnapshot(libraries: [.init(id: "expired", name: "Shows", mediaType: .podcast)])
        }
    }
}
