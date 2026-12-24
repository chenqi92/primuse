import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 服务器上的收藏按收藏的先后、早的在前交给「我喜欢」(新收藏接在末尾,「我喜欢」默认最近喜欢的在前):
/// Plex 按评分时间(没有就按入库时间),Subsonic 按加星时间,Jellyfin / Emby 请服务器按入库时间排。
@MainActor
final class ServerFavoriteOrderTests: XCTestCase {
    func testJellyfinAndEmbyAskForFavoritesInTheOrderTheyWereAdded() async throws {
        for kind in [MediaServerSource.Kind.emby, .jellyfin] {
            let sorts = ServerFavoriteRequests()
            let source = MediaServerSource(
                sourceID: "favorite-order-\(kind)", kind: kind, host: "favorite-order.invalid", port: nil, useSsl: true,
                basePath: nil, username: "family", secret: "family-token", authType: .apiKey,
                requestDataLoader: { request in
                    let url = try XCTUnwrap(request.url)
                    switch url.path {
                    case "/Users/Me":
                        return try Self.response(request, json: #"{"Id":"user-1"}"#)
                    case "/Users/user-1/Items":
                        let query = Self.query(url)
                        sorts.append("\(query["SortBy"] ?? "")/\(query["SortOrder"] ?? "")")
                        XCTAssertEqual(query["Filters"], "IsFavorite")
                        return try Self.response(request, json: #"{"Items":[{"Id":"old"},{"Id":"newer"},{"Id":"newest"}],"TotalRecordCount":3}"#)
                    default:
                        throw URLError(.unsupportedURL)
                    }
                }
            )
            let snapshot = try await source.fetchServerFavorites()
            XCTAssertEqual(snapshot.itemIDs, ["old", "newer", "newest"], "kept in the server's added order")
            XCTAssertTrue(snapshot.isComplete)
            XCTAssertEqual(Set(sorts.values), ["DateCreated,SortName/Ascending"], "\(kind)")
            await source.disconnect()
        }
    }

    /// Plex 按歌名给;交出去时按评分时间排,没有评分时间的用入库时间,两样都没有的在最前。数字和数字字符串都认。
    func testPlexFavoritesFollowTheRatingTimeThenTheAddedTime() async throws {
        let source = MediaServerSource(
            sourceID: "favorite-order-plex", kind: .plex, host: "favorite-order-plex.invalid", port: nil, useSsl: true,
            basePath: nil, username: "family", secret: "family-token", authType: .apiKey,
            requestDataLoader: { request in
                let url = try XCTUnwrap(request.url)
                switch url.path {
                case "", "/":
                    return try Self.response(request, json: #"{"MediaContainer":{"machineIdentifier":"machine-1"}}"#)
                case "/library/sections":
                    return try Self.response(request, json: #"{"MediaContainer":{"Directory":[{"key":"1","title":"Music","type":"artist"}]}}"#)
                case "/library/sections/1/all":
                    return try Self.response(request, json: #"""
                    {"MediaContainer":{"totalSize":5,"Metadata":[
                      {"ratingKey":"a-rated-last","title":"A","userRating":10,"lastRatedAt":1700000900,"addedAt":1600000000},
                      {"ratingKey":"b-no-times","title":"B","userRating":10},
                      {"ratingKey":"c-rated-first","title":"C","userRating":10,"lastRatedAt":"1700000100","addedAt":1690000000},
                      {"ratingKey":44,"title":"D","userRating":9,"addedAt":1700000500},
                      {"ratingKey":"e-bad-time","title":"E","userRating":10,"lastRatedAt":"soon","addedAt":1700000300}
                    ]}}
                    """#)
                default:
                    throw URLError(.unsupportedURL)
                }
            }
        )
        let snapshot = try await source.fetchServerFavorites()
        XCTAssertEqual(snapshot.itemIDs, ["b-no-times", "c-rated-first", "e-bad-time", "44", "a-rated-last"])
        XCTAssertTrue(snapshot.isComplete)
        await source.disconnect()
    }

    /// Navidrome 按加星时间从新到旧给;交出去时倒成早的在前。读不出时间的那首当作最早,清单照样完整。
    func testSubsonicFavoritesFollowTheStarredTime() async throws {
        let host = "favorite-order-subsonic.invalid"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StarredOrderURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let source = SubsonicSource(
            sourceID: host, sourceType: .navidrome, host: host, port: nil, useSsl: true, basePath: nil,
            username: "qa-user", password: "qa-password", session: session
        )
        let snapshot = try await source.fetchServerFavorites()
        XCTAssertEqual(snapshot.itemIDs, ["no-time", "starred-first", "starred-second", "starred-last"])
        XCTAssertTrue(snapshot.isComplete)
        XCTAssertEqual(Set(snapshot.playableSongs.keys), ["starred-last", "starred-second", "starred-first", "no-time"])
        await source.disconnect()
    }

    func testSubsonicStampsKeepTheServerOrderWithoutTimes() throws {
        let json = #"[{"id":"x"},{"id":7,"starred":"not a date"},{"title":"no id","starred":"2026-01-01T00:00:00Z"}]"#
        let stamps = try JSONDecoder().decode([SubsonicStarredStamp].self, from: Data(json.utf8))
        XCTAssertEqual(stamps.map(\.id), ["x", "7", nil])
        XCTAssertEqual(SubsonicStarredStamp.oldestFirst(["x", "7", "y"], stamps: stamps), ["x", "7", "y"])
        XCTAssertEqual(SubsonicStarredStamp.oldestFirst(["x", "y"], stamps: []), ["x", "y"])
    }

    nonisolated private static func query(_ url: URL) -> [String: String] {
        Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                   uniquingKeysWith: { first, _ in first })
    }

    nonisolated private static func response(_ request: URLRequest, json: String) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let response = try XCTUnwrap(HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
        ))
        return (Data(json.utf8), response)
    }
}

/// 不在资料库里的服务器歌曲(搜索结果、服务器专辑里没入库的)菜单里列「喜欢」还是「取消喜欢」(#640):
/// 跟着服务器最近一次说的走,在这里点过、服务器也受理了以后以点的为准。
@MainActor
final class ServerSongLikeTests: XCTestCase {
    func testLikeFollowsTheServerUntilItIsSetHere() async throws {
        let source = MusicSource(name: "Likes", type: .navidrome, host: "likes.invalid", username: "reader")
        try await withLibrary(source) { library, store in
            let song = self.song("lamp", in: source)
            @MainActor func state() -> Bool? { ServerSongLike.state(of: song, library: library) }
            @MainActor func searched(_ liked: Bool?) {
                library.searchFavorites.register(hits: [ServerSearchHit(
                    song: song, sourceName: source.name, sourceType: source.type, isLikedOnServer: liked
                )], sources: store)
            }
            @MainActor func set(_ desired: Bool, refused: Bool = false) async -> Bool {
                await ServerSongLike.set(desired, song: song, library: library, actions: Self.actions { _ in
                    if refused { throw SourceError.connectionFailed("Read only") }
                }, toasts: PMToastPresenter())
            }

            // 起播、入队时登记的没问过服务器:搜到它已经喜欢了,就是喜欢;再入队一次也不会退回去。
            library.searchFavorites.register([song], sources: store)
            XCTAssertEqual(state(), false)
            searched(true)
            XCTAssertEqual(state(), true)
            library.searchFavorites.register([song], sources: store)
            searched(nil)
            XCTAssertEqual(state(), true)

            // 在别的客户端取消、又喜欢上:搜索和专辑页带回来的都跟着变。
            searched(false)
            XCTAssertEqual(state(), false)
            library.searchFavorites.register([song], sources: store, likedOnServer: [song.id])
            XCTAssertEqual(state(), true)

            // 服务器没受理的不算点过。
            let refused = await set(false, refused: true)
            XCTAssertFalse(refused)
            XCTAssertEqual(state(), true)
            searched(false)
            XCTAssertEqual(state(), false)
            searched(true)

            // 取消以后,晚到的结果里还是取消之前的标记,不能又点亮。
            let removed = await set(false)
            XCTAssertTrue(removed)
            searched(true)
            XCTAssertEqual(state(), false)

            // 服务器收下了喜欢,却不写在这首在线歌曲上:不能因此熄掉。
            let added = await set(true)
            XCTAssertTrue(added)
            searched(false)
            XCTAssertEqual(state(), true)
        }
    }

    /// 有的服务器搜索只认曲名,搜专辑、歌手得到的歌是打开专辑补出来的;专辑页里没入库的歌也从那里来。都带着加星标记。
    func testSongsReadThroughAServerAlbumBringTheirLike() async throws {
        let host = "likes-album.invalid"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StarredOrderURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let source = MusicSource(name: "Likes", type: .navidrome, host: host, username: "reader")
        let connector = SubsonicSource(
            sourceID: source.id, sourceType: source.type, host: host, port: nil, useSsl: true, basePath: nil,
            username: "reader", password: "test", session: session, albumCatalogStore: nil
        )
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        try await withLibrary(source) { library, store in
            @MainActor func completed(_ album: Album, holding songs: [Song] = []) async -> AppleMusicAlbumCompletion? {
                await ServerAlbumCompletionService.loadAlbumCompletion(
                    album: album, librarySongs: songs, currentPlayingSong: nil,
                    library: library, sources: [source], sourceManager: manager
                ).completion
            }
            // 搜索结果顶上那一排里的专辑,一首都没入库。
            let remote = Album(id: ServerCatalogAlbumIdentity.albumID(sourceID: source.id, serverAlbumID: "al-1"), title: "Harbor")
            let page = await completed(remote)
            let songs = page?.songs ?? []
            XCTAssertEqual(songs.map(\.title), ["Tide", "Lantern"])
            guard songs.count == 2 else { return }
            XCTAssertEqual(songs.map { ServerSongLike.state(of: $0, library: library) }, [false, true])

            // 资料库里只有其中一首的专辑,补上的那首照样带着,而且以这次读到的为准。
            library.addSongs([songs[0]], affectedSourceIDs: [source.id])
            await library.waitForPendingIndex()
            library.searchFavorites.register([songs[1]], sources: store, likedOnServer: [])
            XCTAssertEqual(ServerSongLike.state(of: songs[1], library: library), false)
            let partial = await completed(Album(id: "local", title: "Harbor"), holding: [songs[0]])
            XCTAssertEqual(partial?.catalogOnlySongIDs, [songs[1].id])
            XCTAssertEqual(ServerSongLike.state(of: songs[1], library: library), true)

            let service = ServerSongSearchService(debounce: .zero, perSourceLimit: 10, perSourceTimeout: .seconds(10))
            service.search(query: "Harbor", sources: [source], featureEnabled: true, sourceOverridesRawValue: "",
                           library: library, sourceManager: manager)
            for _ in 0..<400 where !service.hasCompletedQuery || service.isSearching {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(service.hits.map(\.song.id), [songs[1].id])
            XCTAssertEqual(service.hits.map(\.isLikedOnServer), [true])
            // 从结果里直接播放、入队整张专辑时也一起收下。
            let queued = await service.fetchAlbumSongs(
                for: ServerSearchAlbumHit(albumID: "al-1", title: "Harbor", sourceID: source.id, sourceName: source.name, sourceType: source.type),
                sources: [source], sourceManager: manager
            )
            XCTAssertEqual(queued.likedOnServer, [songs[1].id])
            service.clear()
        }
    }

    /// 移除过的歌仍会被服务器搜到。点喜欢时说的是它被移除了,不是音乐源连不上;能恢复的说去哪恢复。
    func testLikingARemovedSongSaysItWasRemoved() async throws {
        let source = MusicSource(name: "Likes", type: .navidrome, host: "likes.invalid", username: "reader")
        try await withLibrary(source) { library, store in
            let hidden = self.song("lamp", in: source), deleted = self.song("bridge", in: source)
            library.addSongs([hidden, deleted], affectedSourceIDs: [source.id])
            await library.waitForPendingIndex()
            try library.removeSongsFromThisDevice([hidden])
            library.deleteSong(deleted)
            var sent = 0
            let toasts = PMToastPresenter()
            for (song, reason) in [(hidden, "server_song_removed_on_device"), (deleted, "server_song_removed_from_library")] {
                library.searchFavorites.register([song], sources: store)
                XCTAssertEqual(ServerSongLike.state(of: song, library: library), false)
                let liked = await ServerSongLike.set(true, song: song, library: library, actions: Self.actions { _ in
                    sent += 1
                }, toasts: toasts)
                XCTAssertFalse(liked)
                let message = toasts.current?.item.message ?? ""
                XCTAssertTrue(message.hasSuffix(NSLocalizedString(reason, comment: "")), message)
            }
            XCTAssertEqual(sent, 0, "Nothing reaches the server for a song the library would not take back")
        }
    }

    /// 收藏清单读到一半时在这里取消了喜欢:那份清单里还有它,不能又把它收回「我喜欢」。
    func testAFavoritesListReadBeforeUnlikingDoesNotBringTheSongBack() async throws {
        let source = MusicSource(name: "Likes", type: .navidrome, host: "likes.invalid", username: "reader")
        try await withLibrary(source) { library, store in
            let song = self.song("lamp", in: source)
            library.searchFavorites.register([song], sources: store, likedOnServer: [song.id])
            let favorites = FavoritesReadWhile(ServerFavoriteSnapshot(itemIDs: ["lamp"], playableSongs: ["lamp": song])) {
                let removed = await ServerSongLike.set(
                    false, song: song, library: library, actions: Self.actions { _ in }, toasts: PMToastPresenter()
                )
                XCTAssertTrue(removed)
            }
            let surfaces = LikeSurfaces()
            let service = ServerFavoriteSyncService(sourceManager: favorites, sourcesStore: store, library: library, player: surfaces)
            await service.refresh(source: source)
            XCTAssertFalse(library.isLiked(songID: song.id))
            XCTAssertNil(library.song(id: song.id))
            XCTAssertEqual(ServerSongLike.state(of: song, library: library), false)

            // 之后才读的清单照常对:在别的客户端又喜欢上了,就收进来。
            favorites.duringRead = {}
            await service.refresh(source: source)
            XCTAssertTrue(library.isLiked(songID: song.id))
            XCTAssertEqual(ServerSongLike.state(of: song, library: library), true)
        }
    }

    private func song(_ itemID: String, in source: MusicSource) -> Song {
        Song(id: "\(source.id)-\(itemID)", title: itemID, duration: 200, fileFormat: .flac,
             filePath: "/songs/\(itemID).flac", sourceID: source.id, fileSize: 1_000)
    }

    /// 服务器受理了,但没有回读到这首歌:红心只记在这里,不进曲库。
    private static func actions(_ send: @escaping @MainActor (Bool) throws -> Void) -> NowPlayingLibraryActions {
        NowPlayingLibraryActions(
            resolveSong: { _ in throw CocoaError(.fileNoSuchFile) },
            setSearchFavorite: { _, _, desired in
                try send(desired)
                return nil
            }
        )
    }

    private func withLibrary(
        _ source: MusicSource, _ body: @MainActor (MusicLibrary, SourcesStore) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(source.id)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: source.id))
        defer {
            CollectionOnlySongStore.shared.replace([], forSourceID: source.id)
            defaults.removePersistentDomain(forName: source.id)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = SourcesStore(storageDirectoryURL: directory)
        store.add(source)
        let library = MusicLibrary(storageDirectory: directory, searchIndexDefaults: defaults)
        library.searchSources = store
        await library.whenReady()
        do {
            try await body(library, store)
        } catch {
            await library.finishFavoriteTest()
            throw error
        }
        await library.finishFavoriteTest()
    }
}

/// 读收藏清单的途中插进来做一件事,交出去的还是开始读时的那一份。
@MainActor
private final class FavoritesReadWhile: ServerFavoriteManaging {
    private let snapshot: ServerFavoriteSnapshot
    var duringRead: @MainActor () async -> Void

    init(_ snapshot: ServerFavoriteSnapshot, duringRead: @escaping @MainActor () async -> Void) {
        self.snapshot = snapshot
        self.duringRead = duringRead
    }

    func fetchServerFavorites(for source: MusicSource) async throws -> ServerFavoriteSnapshot? {
        await duringRead()
        return snapshot
    }

    func fetchServerFavorites(sourceID: String) async throws -> ServerFavoriteSnapshot? { snapshot }

    func setServerFavorite(for song: Song, source: MusicSource, isFavorite: Bool) async throws -> ServerFavoriteSnapshot? { snapshot }
}

@MainActor
private final class LikeSurfaces: ServerFavoriteSurfacePublishing {
    func republishNowPlayingSurfaces() {}
}

private final class ServerFavoriteRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var values: [String] { lock.withLock { storage } }

    func append(_ value: String) { lock.withLock { storage.append(value) } }
}

/// 答 `getStarred2`:四首加星的歌按加星时间从新到旧,其中一首没有时间。`search3` 只认得专辑 Harbor,里面两首有一首加了星。
private final class StarredOrderURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let json: String
        switch request.url?.path {
        case "/rest/ping.view":
            json = #"{"subsonic-response":{"status":"ok","type":"navidrome","openSubsonic":true}}"#
        case "/rest/getStarred2.view":
            json = #"""
            {"subsonic-response":{"status":"ok","starred2":{"song":[
              {"id":"starred-last","title":"A","suffix":"flac","starred":"2026-11-30T08:00:00.250Z","created":"2020-01-01T00:00:00Z"},
              {"id":"starred-second","title":"B","suffix":"flac","starred":"2026-11-20T08:00:00Z","created":"2026-11-25T00:00:00Z"},
              {"id":"no-time","title":"C","suffix":"flac"},
              {"id":"starred-first","title":"D","suffix":"flac","starred":"2026-11-10T08:00:00Z"}
            ]}}}
            """#
        case "/rest/getMusicFolders.view":
            json = #"{"subsonic-response":{"status":"ok","musicFolders":{"musicFolder":[{"id":1,"name":"Music"}]}}}"#
        case "/rest/search3.view":
            json = #"{"subsonic-response":{"status":"ok","searchResult3":{"album":[{"id":"al-1","name":"Harbor","artist":"North"}]}}}"#
        case "/rest/getAlbum.view":
            json = #"""
            {"subsonic-response":{"status":"ok","album":{"id":"al-1","name":"Harbor","artist":"North","song":[
              {"id":"tide","title":"Tide","album":"Harbor","albumId":"al-1","artist":"North","suffix":"flac","duration":190},
              {"id":"lantern","title":"Lantern","album":"Harbor","albumId":"al-1","artist":"North","suffix":"flac","duration":210,
               "starred":"2026-11-30T08:00:00Z"}
            ]}}}
            """#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
