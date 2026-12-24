import Foundation
import Observation
import Testing
@testable import Primuse
@testable import PrimuseKit

@Suite("Server song search service and connectors")
struct ServerSongSearchTests {
    @Test("Service debounces, deduplicates indexed tracks, preserves source order, and isolates failures")
    @MainActor
    func serviceFansOutDeduplicatesAndIsolatesFailures() async throws {
        let fastSource = MusicSource(id: "src-1", name: "Navidrome", type: .navidrome, isEnabled: true)
        let brokenSource = MusicSource(id: "src-2", name: "Broken", type: .songloft, isEnabled: true)
        let secondSource = MusicSource(id: "src-3", name: "Jellyfin", type: .jellyfin, isEnabled: true)

        let indexedSong = makeSong(id: "local-1", sourceID: "src-1", path: "/songs/1.flac", title: "Already Local")
        let remote1 = makeSong(id: "remote-1", sourceID: "src-1", path: "/songs/2.flac", title: "Fresh One")
        let remote2 = makeSong(id: "remote-2", sourceID: "src-3", path: "/items/9.mp3", title: "Fresh Two")

        let fastConnector = StubSearchingConnector(sourceID: "src-1", result: .success([indexedSong, remote1]))
        let brokenConnector = StubSearchingConnector(sourceID: "src-2", result: .failure(SourceError.connectionFailed("offline")))
        let secondConnector = StubSearchingConnector(sourceID: "src-3", result: .success([remote2]))

        let service = ServerSongSearchService(
            debounce: .milliseconds(30),
            perSourceLimit: 10,
            perSourceTimeout: .seconds(2)
        )

        // Rapidly supersede an earlier query; only the second query should commit.
        service.search(
            query: "old",
            sources: [fastSource, brokenSource, secondSource],
            connectorProvider: { source in
                switch source.id {
                case "src-1": fastConnector
                case "src-2": brokenConnector
                case "src-3": secondConnector
                default: nil
                }
            },
            isLocalSongIndexed: { $0.id == "local-1" }
        )
        service.search(
            query: "fresh",
            sources: [fastSource, brokenSource, secondSource],
            connectorProvider: { source in
                switch source.id {
                case "src-1": fastConnector
                case "src-2": brokenConnector
                case "src-3": secondConnector
                default: nil
                }
            },
            isLocalSongIndexed: { $0.id == "local-1" }
        )

        try await waitUntil { service.hasCompletedQuery && !service.isSearching }

        #expect(service.activeQuery == "fresh")
        #expect(service.failedSourceCount == 1)
        #expect(service.hits.map(\.song.id) == ["remote-1", "remote-2"])
        #expect(service.hits.map(\.sourceName) == ["Navidrome", "Jellyfin"])
        #expect(await fastConnector.recordedQueries == ["fresh"])
    }

    @Test("Service announces the first hits that replace the tapped row, once")
    @MainActor
    func serviceAnnouncesNextHitsOnce() async throws {
        let source = MusicSource(id: "src-1", name: "Navidrome", type: .navidrome, isEnabled: true)
        let empty = StubSearchingConnector(sourceID: "src-1", result: .success([]))
        let found = StubSearchingConnector(sourceID: "src-1", result: .success([
            makeSong(id: "remote-1", sourceID: "src-1", path: "/songs/1.flac", title: "Fresh One"),
        ]))
        let service = ServerSongSearchService(debounce: .zero, perSourceLimit: 10, perSourceTimeout: .seconds(2))
        @MainActor func search(_ query: String, _ connector: StubSearchingConnector) async throws {
            service.search(query: query, sources: [source], connectorProvider: { _ in connector }, isLocalSongIndexed: { _ in false })
            try await waitUntil { service.hasCompletedQuery && !service.isSearching }
        }
        let announced = LockedBox<[Int]>([])
        service.onNextHits = { [weak service] in
            let count = service?.hits.count ?? 0
            announced.withLock { $0.append(count) }
        }

        try await search("nothing", empty)
        #expect(announced.value.isEmpty)
        try await search("fresh", found)
        #expect(announced.value == [1])
        try await search("again", found)
        #expect(announced.value == [1])

        service.onNextHits = { announced.withLock { $0.append(0) } }
        service.clear()
        try await search("after clear", found)
        #expect(announced.value == [1])
    }

    @Test("Service isolates stalled servers with per-source timeout")
    @MainActor
    func serviceTimeoutsDoNotBlockHealthySources() async throws {
        let slowSource = MusicSource(id: "slow", name: "Sleeping NAS", type: .subsonic, isEnabled: true)
        let fastSource = MusicSource(id: "fast", name: "Songloft", type: .songloft, isEnabled: true)
        let fastSong = makeSong(id: "fast-1", sourceID: "fast", path: "/songloft/songs/1.flac", title: "Ready")

        let slowConnector = StubSearchingConnector(sourceID: "slow", delay: .seconds(5), result: .success([]))
        let fastConnector = StubSearchingConnector(sourceID: "fast", result: .success([fastSong]))

        let service = ServerSongSearchService(
            debounce: .zero,
            perSourceLimit: 10,
            perSourceTimeout: .milliseconds(80)
        )
        service.search(
            query: "ready",
            sources: [slowSource, fastSource],
            connectorProvider: { $0.id == "slow" ? slowConnector : fastConnector },
            isLocalSongIndexed: { _ in false }
        )

        try await waitUntil { service.hasCompletedQuery && !service.isSearching }
        #expect(service.hits.map(\.song.id) == ["fast-1"])
        #expect(service.failedSourceCount == 1)
    }

    @Test("SongloftSource.searchServerSongs queries /songs with keyword and skips radio/video")
    func songloftSearchFiltersRadioAndVideo() async throws {
        let transport = SongloftRequestTransport(
            data: { request in
                let path = request.url?.path ?? ""
                let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
                if path.hasSuffix("/auth/login") {
                    let body = #"{"access_token":"a","refresh_token":"r","expires_in":3600}"#
                    return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                let keyword = query.first(where: { $0.name == "keyword" })?.value
                let body: String
                if keyword == "某首歌" {
                    body = """
                    {"songs":[
                      {"id":10,"type":"local","title":"某首歌","artist":"陈试声","album":"暮色航线","duration":269,"format":"flac"},
                      {"id":11,"type":"radio","title":"某首歌电台","format":"mp3"},
                      {"id":12,"type":"local","title":"某首歌MV","format":"mp4","is_video":true}
                    ],"total":3,"limit":10,"offset":0}
                    """
                } else {
                    body = #"{"songs":[],"total":0,"limit":1,"offset":0}"#
                }
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            download: { _ in throw SongloftServiceError.invalidResponse }
        )
        let connector = SongloftSource(
            sourceID: "sl-1",
            host: "192.168.0.2",
            port: 58091,
            useSSL: false,
            basePath: nil,
            username: "u",
            password: "p",
            transport: transport
        )

        let songs = try await connector.searchServerSongs(query: "某首歌", limit: 10)
        #expect(songs.count == 1)
        #expect(songs.first?.title == "某首歌")
        #expect(songs.first?.filePath == "/songloft/songs/10.flac")
    }

    @Test("MediaServerSource.searchServerSongs respects excluded libraries on Jellyfin")
    func jellyfinSearchRespectsExcludedLibraries() async throws {
        let requestedParents = LockedBox<[String]>([])
        let loader: MediaServerSource.RequestDataLoader = { request in
            let url = request.url!
            let path = url.path
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let body: String
            if path.hasSuffix("/Users/Me") {
                body = #"{"Id":"u1"}"#
            } else if path.hasSuffix("/Users/u1/Views") {
                body = """
                {"Items":[
                  {"Id":"lib-music","Name":"Music","CollectionType":"music"},
                  {"Id":"lib-hidden","Name":"Hidden","CollectionType":"music"}
                ]}
                """
            } else if path.hasSuffix("/Library/VirtualFolders") {
                body = "[]"
            } else if path.hasSuffix("/Users/u1/Items") {
                let parent = items.first(where: { $0.name == "ParentId" })?.value ?? ""
                requestedParents.withLock { $0.append(parent) }
                let term = items.first(where: { $0.name == "searchTerm" })?.value ?? ""
                if parent == "lib-music", term == "纸船" {
                    body = """
                    {"TotalRecordCount":1,"Items":[
                      {"Id":"item-42","Name":"纸船","Album":"某张专辑","Artists":["陈试声"],
                       "RunTimeTicks":2230000000,"Path":"/music/zhichuan.flac",
                       "MediaSources":[{"Container":"flac","Size":25000000,"Path":"/music/zhichuan.flac"}]}
                    ]}
                    """
                } else {
                    body = #"{"TotalRecordCount":0,"Items":[]}"#
                }
            } else {
                body = "{}"
            }
            return (
                Data(body.utf8),
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            )
        }

        let connector = MediaServerSource(
            sourceID: "jf-1",
            kind: .jellyfin,
            host: "192.168.0.2",
            port: 8097,
            useSsl: false,
            basePath: nil,
            username: "u",
            secret: "api-key",
            authType: .apiKey,
            excludedLibraryIDs: ["lib-hidden"],
            requestDataLoader: loader
        )

        let songs = try await connector.searchServerSongs(query: "纸船", limit: 15)
        #expect(songs.count == 1)
        #expect(songs.first?.title == "纸船")
        #expect(songs.first?.serverLibraryID == "lib-music")
        #expect(requestedParents.value == ["lib-music"])
    }

    @Test("SubsonicSource search3 handles single-object JSON, filters video/dir, expands title-only albums, and avoids redundant search2 on OpenSubsonic")
    func subsonicSearch3CompatibilityAndAlbumFallback() async throws {
        let host = "subsonic-search-\(UUID().uuidString.lowercased()).local"
        SubsonicSearchStubURLProtocol.register(host: host) { request in
            let url = request.url!
            let path = url.path
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let body: String
            if path.hasSuffix("/ping.view") {
                body = #"{"subsonic-response":{"status":"ok","type":"navidrome","openSubsonic":true}}"#
            } else if path.hasSuffix("/getOpenSubsonicExtensions.view") {
                body = #"{"subsonic-response":{"status":"ok","openSubsonicExtensions":[{"name":"formPost"}]}}"#
            } else if path.hasSuffix("/getMusicFolders.view") {
                body = #"{"subsonic-response":{"status":"ok","musicFolders":{"musicFolder":[{"id":1,"name":"Music"},{"id":"2","name":"Hidden"}]}}}"#
            } else if path.hasSuffix("/search3.view") {
                let q = items.first(where: { $0.name == "query" })?.value ?? ""
                let folder = items.first(where: { $0.name == "musicFolderId" })?.value ?? ""
                #expect(folder == "1")
                if q == "单曲测试" {
                    // Single-object song + integer ID + mixed video/dir items tested via array
                    body = """
                    {"subsonic-response":{"status":"ok","searchResult3":{
                      "album":{"id":88,"name":"月光练习曲","artist":"陈试声","year":"2001","coverArt":88},
                      "song":[
                        {"id":501,"title":"晚风里的纸船","artist":"陈试声","album":"月光练习曲","suffix":"flac","duration":234,"isDir":false,"isVideo":false},
                        {"id":502,"title":"MV视频","suffix":"mp4","isVideo":true},
                        {"id":503,"title":"文件夹","isDir":true}
                      ]
                    }}}
                    """
                } else if q == "仅专辑命中" {
                    body = """
                    {"subsonic-response":{"status":"ok","searchResult3":{
                      "album":{"id":"alb-only","name":"暮色航线","artist":"陈试声"},
                      "song":[]
                    }}}
                    """
                } else {
                    body = #"{"subsonic-response":{"status":"ok","searchResult3":{}}}"#
                }
            } else if path.hasSuffix("/getAlbum.view") {
                body = """
                {"subsonic-response":{"status":"ok","album":{
                  "id":"alb-only","name":"暮色航线","artist":"陈试声",
                  "song":{"id":"trk-77","title":"某首歌","artist":"陈试声","album":"暮色航线","suffix":"flac","duration":269}
                }}}
                """
            } else if path.hasSuffix("/search2.view") {
                Issue.record("OpenSubsonic/Navidrome must not fall back to search2")
                body = #"{"subsonic-response":{"status":"ok"}}"#
            } else {
                body = #"{"subsonic-response":{"status":"ok"}}"#
            }
            return (200, Data(body.utf8))
        }
        defer { SubsonicSearchStubURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SubsonicSearchStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        // Added via generic `.subsonic` type, yet `ping` identifies `navidrome` so library exclusion applies.
        let connector = SubsonicSource(
            sourceID: "sub-1",
            sourceType: .subsonic,
            host: host,
            port: 4533,
            useSsl: false,
            basePath: nil,
            username: "u",
            password: "p",
            excludedLibraryIDs: ["2"],
            session: session,
            albumCatalogStore: nil
        )

        let direct = try await connector.searchServerCatalog(query: "单曲测试", songLimit: 10, albumLimit: 5)
        #expect(direct.songs.map(\.title) == ["晚风里的纸船"])
        #expect(direct.albums.map(\.title) == ["月光练习曲"])
        #expect(direct.albums.first?.coverArtReference == "subsonic-cover/88")

        let expanded = try await connector.searchServerSongs(query: "仅专辑命中", limit: 10)
        #expect(expanded.map(\.title) == ["某首歌"])
    }

    enum FavoriteReply: CaseIterable {
        case delayed, notStarredYet, differentID, confirmed, rejected, unstarRejected
    }

    @Test("A search result can be starred without a local file, and only a confirmed matching ID joins Liked Songs",
          arguments: FavoriteReply.allCases)
    @MainActor
    func favoriteFromPlayback(_ reply: FavoriteReply) async throws {
        let host = "favorite-search-\(UUID().uuidString.lowercased()).invalid"
        let source = MusicSource(name: "Search", type: .subsonic, host: host, username: "reader")
        let requests = LockedBox<[String]>([])
        let child = #""id":"preview.a+1","title":"远灯","suffix":"m4a","duration":198"#
        SubsonicSearchStubURLProtocol.register(host: host) { request in
            let url = request.url!
            let method = url.deletingPathExtension().lastPathComponent
            let body: String
            if ["star", "unstar", "getSong"].contains(method) {
                let params = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                #expect(params.filter { $0.name == "id" }.compactMap(\.value) == ["preview.a+1"])
                #expect(!params.contains { ["albumId", "artistId"].contains($0.name) })
                requests.withLock { $0.append(method) }
            }
            switch method {
            case "search3":
                body = #"{"status":"ok","searchResult3":{"song":[{\#(child)}]}}"#
            case "star" where reply == .rejected, "unstar" where reply == .unstarRejected:
                body = #"{"status":"failed","error":{"code":50,"message":"Not allowed"}}"#
            case "getSong" where reply == .notStarredYet:
                body = #"{"status":"ok","song":{\#(child)}}"#
            case "getSong" where reply == .confirmed:
                body = #"{"status":"ok","song":{\#(child),"starred":"2026-01-01T00:00:00Z"}}"#
            case "getSong" where reply == .differentID:
                body = #"{"status":"ok","song":{"id":"imported","title":"远灯","starred":"2026-01-01T00:00:00Z"}}"#
            case "getSong":
                body = #"{"status":"failed","error":{"code":70,"message":"Not indexed yet"}}"#
            case "getStarred2", "stream", "download":
                Issue.record("Unexpected request for a search favorite: \(method)")
                body = #"{"status":"ok"}"#
            default:
                body = #"{"status":"ok"}"#
            }
            return (200, Data(#"{"subsonic-response":\#(body)}"#.utf8))
        }
        defer { SubsonicSearchStubURLProtocol.unregister(host: host) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SubsonicSearchStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let connector = SubsonicSource(
            sourceID: source.id, sourceType: source.type, host: host, port: nil, useSsl: true,
            basePath: nil, username: "reader", password: "test", session: session, albumCatalogStore: nil
        )
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let hits = try await connector.searchServerSongs(query: "远灯", limit: 5)
        let song = try #require(hits.first)
        try await withFavoriteLibrary(source) { library, store in
            let existing = makeSong(id: "local", sourceID: source.id, path: "/songs/old.flac", title: song.title)
            library.addSongs([existing])
            library.setLiked(songID: existing.id, isLiked: true, propagatesServerMutation: false)
            var writes: [Bool] = []
            library.likedStateMutationHandler = { _, _, desired in writes.append(desired) }
            let actions = NowPlayingLibraryActions(
                resolveSong: { song in
                    guard let stored = library.song(id: song.id) else { throw CocoaError(.fileNoSuchFile) }
                    return stored
                },
                setSearchFavorite: { try await manager.setSearchFavorite(source: $0, itemID: $1, desired: $2) }
            )
            library.searchFavorites.register(hits, sources: store)
            #expect(library.song(id: song.id) == nil)
            let accepted = await actions.perform(.like(true), song: song, library: library)
            #expect(accepted == (reply != .rejected))
            #expect((actions.failureMessage != nil) == (reply == .rejected))
            #expect(library.isLiked(songID: existing.id))
            #expect(writes.isEmpty)
            #expect(library.isLiked(songID: song.id) == (reply == .confirmed))
            #expect((library.song(id: song.id) != nil) == (reply == .confirmed))
            #expect(NowPlayingLibraryActions.isLiked(song, library: library) == accepted)
            if reply == .rejected {
                #expect(requests.value == ["star"])
            } else {
                #expect(requests.value == ["star", "getSong"])
                let removed = await actions.perform(.like(false), song: song, library: library)
                #expect(removed == (reply != .unstarRejected))
                #expect((actions.failureMessage != nil) == (reply == .unstarRejected))
                #expect(NowPlayingLibraryActions.isLiked(song, library: library) == (reply == .unstarRejected))
                if reply == .confirmed {
                    #expect(writes == [false])
                    #expect(requests.value == ["star", "getSong"])
                } else {
                    #expect(writes.isEmpty)
                    #expect(requests.value == ["star", "getSong", "unstar"])
                }
            }
        }
    }

    @Test("Import times count from the request up to now and at most fifteen minutes later, both ends included")
    @MainActor
    func importTimeBoundaries() {
        let requested = Date(timeIntervalSince1970: 1_790_000_000)
        func answers(created: TimeInterval, starred: TimeInterval, now: TimeInterval = 3600) -> Bool {
            SubsonicSearchFavorites.isImport(
                created: requested.addingTimeInterval(created), starred: requested.addingTimeInterval(starred),
                answering: requested, now: requested.addingTimeInterval(now)
            )
        }
        #expect(answers(created: 0, starred: 0))
        #expect(!answers(created: -1, starred: 0))
        #expect(!answers(created: 0, starred: -1))
        #expect(answers(created: 1, starred: 900))
        #expect(answers(created: 900, starred: 1))
        #expect(!answers(created: 1, starred: 901))
        #expect(!answers(created: 901, starred: 1))
        #expect(answers(created: 5, starred: 10, now: 10))
        #expect(!answers(created: 5, starred: 11, now: 10))
        #expect(!answers(created: 11, starred: 5, now: 10))
    }

    @Test("Only queued Subsonic search songs can use the online path, and account changes invalidate replies")
    @MainActor
    func searchFavoriteScope() async throws {
        let source = MusicSource(name: "Search", type: .navidrome, host: "library.invalid", username: "reader")
        try await withFavoriteLibrary(source) { library, store in
            let song = makeSong(id: "one", sourceID: source.id, path: "/songs/one.flac", title: "纸桥")
            let invalid = makeSong(id: "two", sourceID: source.id, path: "/songs/dir/two.flac", title: "纸桥")
            var calls = 0
            let actions = NowPlayingLibraryActions(
                resolveSong: { _ in throw CocoaError(.fileNoSuchFile) },
                setSearchFavorite: { _, _, _ in
                    calls += 1
                    store.updateLocal(source.id) { $0.username = "other" }
                    return song
                }
            )
            let missing = await actions.perform(.like(true), song: song, library: library)
            #expect(!missing)
            library.searchFavorites.register([song, invalid], sources: store)
            let invalidResult = await actions.perform(.like(true), song: invalid, library: library)
            let playlist = await actions.perform(.addToPlaylist, song: song, library: library)
            #expect(!invalidResult && !playlist && calls == 0)
            let stale = await actions.perform(.like(true), song: song, library: library)
            let repeated = await actions.perform(.like(true), song: song, library: library)
            #expect(!stale && !repeated && calls == 1)
            #expect(!library.isLiked(songID: song.id))
            #expect(!library.searchFavorites.isLiked(song.id, library: library))
        }
    }

    @MainActor
    private final class FavoritePublisher: ServerFavoriteSurfacePublishing {
        func republishNowPlayingSurfaces() {}
    }

    enum ImportCase: CaseIterable {
        case sync, onDemand, rejected, ambiguous, existing, oldStar, differentAlbum, differentDuration
        case incomplete, unknownTime, otherAccount, sameMetadataRequests
    }

    @Test("An imported favorite follows one fresh recording on the same account and keeps using library writeback",
          arguments: ImportCase.allCases)
    @MainActor
    func importedSearchFavorite(_ scenario: ImportCase) async throws {
        let host = "favorite-import-\(UUID().uuidString.lowercased()).invalid"
        let source = MusicSource(name: "Bridge", type: .subsonic, host: host, username: "reader")
        let mutations = LockedBox<[String]>([])
        let importedLiked = LockedBox(true)
        let reads = LockedBox(0)
        SubsonicSearchStubURLProtocol.register(host: host) { request in
            let url = request.url!
            let method = url.deletingPathExtension().lastPathComponent
            let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value ?? ""
            var body = #""status":"ok""#
            let tags = #""title":"Cold Sky","artist":"North","album":"Ice","duration":190"#
            switch method {
            case "search3":
                body += #","searchResult3":{"song":[{"id":"stream","suffix":"m4a",\#(tags)},{"id":"other","suffix":"m4a",\#(tags)}]}"#
            case "getSong":
                body = #""status":"failed","error":{"code":70,"message":"Not indexed"}"#
            case "star", "unstar":
                mutations.withLock { $0.append("\(method):\(id)") }
                if id == "saved" {
                    if scenario == .rejected && method == "unstar" {
                        body = #""status":"failed","error":{"code":50,"message":"Read only"}"#
                    } else {
                        importedLiked.withLock { $0 = method == "star" }
                    }
                }
            case "getStarred2":
                reads.withLock { $0 += 1 }
                let now = ISO8601DateFormatter().string(from: Date())
                let old = "2001-01-01T00:00:00Z"
                var rows = [#"{"id":"prior","title":"Another song","suffix":"mp3","starred":"\#(old)","created":"\#(old)"}"#]
                if importedLiked.value {
                    let created = scenario == .existing ? old : now
                    let starred = scenario == .oldStar ? old : now
                    let stamp = scenario == .unknownTime ? "" : #","starred":"\#(starred)""#
                    let album = scenario == .differentAlbum ? "Ice (Live)" : "Ice"
                    let duration = scenario == .differentDuration ? 198 : 191
                    let saved = #""title":"Cold   SKY","artist":"North","album":"\#(album)","duration":\#(duration),"suffix":"mp3","created":"\#(created)"\#(stamp)"#
                    rows.append(#"{"id":"saved",\#(saved)}"#)
                    if scenario == .ambiguous { rows.append(#"{"id":"extra",\#(saved)}"#) }
                    if scenario == .incomplete { rows.append(#"{"title":"Unreadable"}"#) }
                }
                body += #","starred2":{"song":[\#(rows.joined(separator: ","))]}"#
            default: break
            }
            return (200, Data(#"{"subsonic-response":{\#(body)}}"#.utf8))
        }
        defer { SubsonicSearchStubURLProtocol.unregister(host: host) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SubsonicSearchStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let connector = SubsonicSource(
            sourceID: source.id, sourceType: source.type, host: host, port: nil, useSsl: true,
            basePath: nil, username: "reader", password: "test", session: session, albumCatalogStore: nil
        )
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let hits = try await connector.searchServerSongs(query: "Cold Sky", limit: 5)
        let online = try #require(hits.first)
        try await withFavoriteLibrary(source) { library, store in
            let sync = ServerFavoriteSyncService(sourceManager: manager, sourcesStore: store, library: library, player: FavoritePublisher())
            library.likedStateMutationHandler = { [weak sync] in sync?.localLikedStateDidChange(song: $0, previous: $1, desired: $2) }
            let actions = NowPlayingLibraryActions(
                resolveSong: { _ in throw CocoaError(.fileNoSuchFile) },
                setSearchFavorite: { try await manager.setSearchFavorite(source: $0, itemID: $1, desired: $2) },
                readFavorites: { source in
                    let snapshot = try await manager.fetchServerFavorites(for: source)
                    if scenario == .otherAccount { store.updateLocal(source.id) { $0.username = "changed" } }
                    return snapshot
                }
            )
            library.searchFavorites.register(hits, sources: store)
            let liked = await actions.perform(.like(true), song: online, library: library)
            #expect(liked && reads.value == 0)
            if scenario == .sameMetadataRequests {
                let other = try #require(hits.last)
                _ = await actions.perform(.like(true), song: other, library: library)
            }
            if scenario == .sync {
                await sync.refresh(source: source)
                #expect(reads.value == 1)
                #expect(NowPlayingLibraryActions.isLiked(online, library: library))
            }
            let removed = await actions.perform(.like(false), song: online, library: library)
            await sync.waitForPendingMutations(sourceID: source.id)
            #expect(library.song(id: online.id) == nil)
            if scenario == .otherAccount {
                #expect(!removed && mutations.value == ["star:stream"])
                return
            }
            #expect(removed)
            guard [.sync, .onDemand, .rejected].contains(scenario) else {
                #expect(mutations.value.last == "unstar:stream")
                #expect(importedLiked.value)
                #expect(!NowPlayingLibraryActions.isLiked(online, library: library))
                return
            }
            #expect(mutations.value == ["star:stream", "unstar:saved"])
            #expect(NowPlayingLibraryActions.isLiked(online, library: library) == (scenario == .rejected))
            #expect(importedLiked.value == (scenario == .rejected))
            if scenario == .rejected { return }
            #expect(reads.value == 2)
            let again = await actions.perform(.like(true), song: online, library: library)
            await sync.waitForPendingMutations(sourceID: source.id)
            #expect(again && importedLiked.value)
            #expect(mutations.value == ["star:stream", "unstar:saved", "star:saved"])
            #expect(NowPlayingLibraryActions.isLiked(online, library: library))
            #expect(library.likedSongIDs(fromSourceID: source.id)?.count == 2)
        }
    }

    @Test("The result menu lists Like only for servers that take a song outside the library")
    @MainActor
    func resultMenuOffersLikeByServer() async throws {
        let first = MusicSource(name: "Search", type: .navidrome, host: "library.invalid", username: "reader")
        try await withFavoriteLibrary(first) { library, store in
            for type in MusicSourceType.allCases where ServerSearchAvailabilityPolicy.supportsServerSearch(type) {
                let server = MusicSource(name: type.rawValue, type: type, host: "\(type.rawValue).invalid", username: "reader")
                store.add(server)
                let path = switch type {
                case .jellyfin, .emby, .plex: "/items/7.flac"
                case .songloft: "/songloft/songs/7.flac"
                case .fnMusic: "/fnmusic/tracks/7.flac"
                default: "/songs/7.flac"
                }
                let song = makeSong(id: "\(type.rawValue)-7", sourceID: server.id, path: path, title: "纸桥")
                let expected: Bool? = [.navidrome, .subsonic, .zspace].contains(type) ? false : nil
                #expect(ServerSongLike.state(of: song, library: library) == expected, "\(type.rawValue)")
            }
            let nested = makeSong(id: "nested", sourceID: first.id, path: "/songs/dir/7.flac", title: "纸桥")
            #expect(ServerSongLike.state(of: nested, library: library) == nil)

            // 每次搜索都登记一批：放掉的是最久没碰过的，刚点播的那首留着。
            let batch = (0..<LibraryScale.maxMaterializedRows).map {
                makeSong(id: "r\($0)", sourceID: first.id, path: "/songs/r\($0).flac", title: "纸桥")
            }
            library.searchFavorites.register(batch, sources: store)
            library.searchFavorites.register([batch[0]], sources: store)
            library.searchFavorites.register([makeSong(id: "new", sourceID: first.id, path: "/songs/new.flac", title: "纸桥")], sources: store)
            #expect(library.searchFavorites.target(for: batch[0], library: library) != nil)
            #expect(library.searchFavorites.target(for: batch[1], library: library) == nil)
        }
    }

    @Test("Liking from the result menu reaches the server that gave the song and starts from what that server says")
    @MainActor
    func likeFromResultMenu() async throws {
        let host = "menu-like-\(UUID().uuidString.lowercased()).invalid"
        let source = MusicSource(name: "Search", type: .subsonic, host: host, username: "reader")
        let sent = LockedBox<[String]>([])
        SubsonicSearchStubURLProtocol.register(host: host) { request in
            let url = request.url!
            let method = url.deletingPathExtension().lastPathComponent
            let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value ?? ""
            var body = #""status":"ok""#
            switch method {
            case "search3":
                let rows = [("plain", ""), ("second", ""), ("refused", ""), ("starred", #","starred":"2026-01-01T00:00:00Z""#)]
                    .map { #"{"id":"\#($0.0)","title":"\#($0.0)","suffix":"m4a","duration":198\#($0.1)}"# }
                body += #","searchResult3":{"song":[\#(rows.joined(separator: ","))]}"#
            case "star", "unstar":
                sent.withLock { $0.append("\(method):\(id)") }
                if id == "refused" { body = #""status":"failed","error":{"code":0,"message":"Read only"}"# }
            case "getSong":
                body = #""status":"failed","error":{"code":70,"message":"Not indexed yet"}"#
            default: break
            }
            return (200, Data(#"{"subsonic-response":{\#(body)}}"#.utf8))
        }
        defer { SubsonicSearchStubURLProtocol.unregister(host: host) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SubsonicSearchStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let connector = SubsonicSource(
            sourceID: source.id, sourceType: source.type, host: host, port: nil, useSsl: true,
            basePath: nil, username: "reader", password: "test", session: session, albumCatalogStore: nil
        )
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let service = ServerSongSearchService(debounce: .zero, perSourceLimit: 10, perSourceTimeout: .seconds(10))
        let toasts = PMToastPresenter()
        try await withFavoriteLibrary(source) { library, _ in
            @MainActor func search(_ query: String) async throws {
                service.search(query: query, sources: [source], featureEnabled: true, sourceOverridesRawValue: "",
                               library: library, sourceManager: manager)
                try await waitUntil(timeout: .seconds(10)) { service.hasCompletedQuery && !service.isSearching }
            }
            @MainActor func state(_ song: Song) -> Bool? { ServerSongLike.state(of: song, library: library) }
            @MainActor func like(_ desired: Bool, _ song: Song) async -> Bool {
                await ServerSongLike.set(desired, song: song, library: library, actions: NowPlayingLibraryActions(
                    resolveSong: { _ in throw CocoaError(.fileNoSuchFile) },
                    setSearchFavorite: { try await manager.setSearchFavorite(source: $0, itemID: $1, desired: $2) }
                ), toasts: toasts)
            }

            try await search("lamp")
            let songs = service.hits.map(\.song)
            try #require(songs.map(\.title) == ["plain", "second", "refused", "starred"])
            #expect(songs.map { state($0) } == [false, false, false, true])
            // 菜单关着时服务器收下了，再打开要看到新的状态：读过的状态得能通知。
            let changed = LockedBox(false)
            _ = withObservationTracking { state(songs[0]) } onChange: { changed.withLock { $0 = true } }

            let one = Task { await like(true, songs[0]) }
            let two = Task { await like(true, songs[1]) }
            let accepted = await [one.value, two.value]
            #expect(accepted == [true, true])
            #expect(sent.value.sorted() == ["star:plain", "star:second"])
            #expect(changed.value)
            #expect(toasts.current?.item.tone == .standard)

            let refused = await like(true, songs[2])
            #expect(!refused)
            #expect(toasts.current?.item.tone == .error)
            #expect(toasts.current?.item.message.contains("refused") == true)

            let removed = await like(false, songs[3])
            #expect(removed)
            #expect(sent.value.last == "unstar:starred")
            #expect(songs.map { state($0) } == [true, true, false, false])

            // 晚到的结果里还是取消之前的标记，不能把刚取消的又点亮。
            try await search("lamp again")
            #expect(service.hits.last?.isLikedOnServer == true)
            #expect(songs.map { state($0) } == [true, true, false, false])

            // 结果还列着时来源转成离线模式：菜单里照样能点，说明是哪个来源离线了。
            manager.syncOfflineModeSources([source])
            manager.setSourceManuallyOffline(true, sourceID: source.id)
            defer { manager.setSourceManuallyOffline(false, sourceID: source.id) }
            let offline = await like(true, songs[3])
            #expect(!offline)
            #expect(state(songs[3]) == false)
            #expect(toasts.current?.item.message.contains(source.name) == true)
            service.clear()
        }
    }

    @MainActor
    private func withFavoriteLibrary(
        _ source: MusicSource, body: @MainActor (MusicLibrary, SourcesStore) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(source.id)
        let defaults = try #require(UserDefaults(suiteName: source.id))
        defer {
            CollectionOnlySongStore.shared.replace([], forSourceID: source.id)
            defaults.removePersistentDomain(forName: source.id)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = SourcesStore(storageDirectoryURL: directory)
        store.add(source)
        weak var catalog: LibraryCatalog?
        var failure: Error?
        do {
            let library = MusicLibrary(storageDirectory: directory, searchIndexDefaults: defaults)
            library.searchSources = store
            await library.whenReady()
            do { try await body(library, store) } catch { failure = error }
            await library.finishFavoriteTest()
            catalog = library.catalogHost?.mirror.caughtUpCatalog
        }
        // 初始化时的只读快照也持有实时目录，等它们全部释放再清理 SQLite 文件。
        try await waitUntil { catalog == nil }
        if let failure { throw failure }
    }

    @Test("A revoked key stops library search and lyric fallback at the rejected endpoint")
    func revokedSubsonicKey() async throws {
        let host = "revoked-\(UUID().uuidString.lowercased()).invalid"
        let paths = LockedBox<[String]>([])
        let rejected = Data(#"{"subsonic-response":{"status":"failed","error":{"code":44,"message":"key not found"}}}"#.utf8)
        SubsonicSearchStubURLProtocol.register(host: host) { request in
            let name = request.url!.lastPathComponent
            paths.withLock { $0.append(name) }
            if name == "tokenInfo.view" {
                return (200, Data(#"{"subsonic-response":{"status":"ok","type":"navidrome","tokenInfo":{"username":"reader"}}}"#.utf8))
            }
            return (200, rejected)
        }
        defer { SubsonicSearchStubURLProtocol.unregister(host: host) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SubsonicSearchStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let source = SubsonicSource(sourceID: host, sourceType: .navidrome, host: host, port: nil, useSsl: true,
                                    basePath: nil, username: "", password: "key", authType: .apiKey, session: session)
        do {
            _ = try await source.searchServerSongs(query: "field", limit: 1)
            Issue.record("Revoked key accepted")
        } catch SourceError.authenticationFailed {}
        #expect(paths.value == ["tokenInfo.view", "getMusicFolders.view"])

        let target = OpenSubsonicScraperTarget(
            id: "server", displayName: "Server", baseURL: URL(string: "https://\(host)")!, username: "",
            password: "key", profile: .init(sourceType: .navidrome, authType: .apiKey), alternateTLSValidationHostname: nil
        )
        let scraper = OpenSubsonicScraper(targets: [target]) { request, _ in
            let url = request.url!
            paths.withLock { $0.append(url.lastPathComponent) }
            let ok = Data(#"{"subsonic-response":{"status":"ok","openSubsonic":true}}"#.utf8)
            let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (url.lastPathComponent == "ping.view" ? ok : rejected, http)
        }
        do {
            _ = try await scraper.getLyrics(externalId: "server|song")
            Issue.record("Revoked key treated as missing lyrics")
        } catch SourceError.authenticationFailed {}
        #expect(paths.value.dropFirst(2) == ["ping.view", "getLyricsBySongId.view"])
    }

    @Test("OpenSubsonicScraper strips credentials on save and scrapes metadata, credential-free covers, and structured lyrics via search3",
          arguments: [SourceAuthType.password, .apiKey])
    func openSubsonicScraperEndToEnd(authType: SourceAuthType) async throws {
        let suite = "com.primuse.tests.opensubsonicScraper.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = OpenSubsonicScraperSettings(
            reusesMusicSources: false,
            servers: [OpenSubsonicScraperServer(id: "srv-1", name: "My Navidrome", address: "https://music.example.com", username: "alice", password: "secret")]
        )
        settings.save(defaults: defaults)
        let persisted = OpenSubsonicScraperSettings.load(defaults: defaults)
        #expect(persisted.servers.first?.password == nil)

        let target = OpenSubsonicScraperTarget(
            id: "srv-1",
            displayName: "My Navidrome",
            baseURL: URL(string: "http://192.168.1.50:4533")!,
            username: "alice",
            password: "secret",
            profile: .init(sourceType: .navidrome, authType: authType),
            alternateTLSValidationHostname: nil
        )

        let scraper = OpenSubsonicScraper(targets: [target]) { request, _ in
            let url = request.url!
            let path = url.path
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if authType == .apiKey {
                #expect(query.contains(URLQueryItem(name: "apiKey", value: "secret")))
                #expect(query.allSatisfy { !["u", "p", "t", "s"].contains($0.name) })
            } else {
                #expect(!query.contains { $0.name == "apiKey" })
            }
            let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": path.hasSuffix("/getCoverArt.view") ? "image/jpeg" : "application/json"])!
            if path.hasSuffix("/ping.view") {
                return (Data(#"{"subsonic-response":{"status":"ok","type":"navidrome","openSubsonic":true}}"#.utf8), http)
            }
            if path.hasSuffix("/search3.view") {
                let body = """
                {"subsonic-response":{"status":"ok","searchResult3":{"song":{
                  "id":9001,"title":"晚风","artist":"陈试声","album":"纸船集","year":2005,"track":1,"duration":226,"genre":"Pop","coverArt":"al-9001"
                }}}}
                """
                return (Data(body.utf8), http)
            }
            if path.hasSuffix("/getSong.view") {
                let body = """
                {"subsonic-response":{"status":"ok","song":{
                  "id":"9001","title":"晚风","artist":"陈试声","displayAlbumArtist":"陈试声","album":"纸船集","year":2005,"track":1,"discNumber":1,"duration":226,"genre":"Pop","coverArt":"al-9001"
                }}}
                """
                return (Data(body.utf8), http)
            }
            if path.hasSuffix("/getLyricsBySongId.view") {
                let body = """
                {"subsonic-response":{"status":"ok","lyricsList":{"structuredLyrics":[{
                  "lang":"zho","synced":true,"line":[{"start":1000,"value":"一盏月色的风铃"},{"start":4500,"value":"在纸窗外轻响"}]
                }]}}}
                """
                return (Data(body.utf8), http)
            }
            if path.hasSuffix("/getCoverArt.view") {
                return (Data([0xFF, 0xD8, 0xFF, 0xD9]), http)
            }
            return (Data(#"{"subsonic-response":{"status":"ok"}}"#.utf8), http)
        }

        let search = try await scraper.search(query: "晚风", artist: "陈试声", album: "纸船集", limit: 5)
        #expect(search.items.count == 1)
        let item = try #require(search.items.first)
        #expect(item.title == "晚风")
        #expect(item.coverUrl?.contains("secret") == false)
        #expect(item.coverUrl?.hasPrefix("opensubsonic-scraper://") == true)

        let detail = try await scraper.getDetail(externalId: item.externalId)
        #expect(detail?.album == "纸船集")
        #expect(detail?.discNumber == 1)

        let lyrics = try await scraper.getLyrics(externalId: item.externalId)
        #expect(lyrics?.lrcContent?.contains("一盏月色的风铃") == true)

        let coverBytes = try await scraper.downloadCoverData(from: item.coverUrl!)
        #expect(coverBytes == Data([0xFF, 0xD8, 0xFF, 0xD9]))
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(3),
        condition: @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() {
            guard clock.now < deadline else {
                Issue.record("Timed out waiting for server search completion")
                return
            }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    private func makeSong(id: String, sourceID: String, path: String, title: String) -> Song {
        Song(
            id: id,
            title: title,
            duration: 200,
            fileFormat: .flac,
            filePath: path,
            sourceID: sourceID,
            fileSize: 1_000
        )
    }
}

private actor StubSearchingConnector: ServerSongSearchingConnector {
    let sourceID: String
    let delay: Duration
    let result: Result<[Song], Error>
    private(set) var recordedQueries: [String] = []

    init(sourceID: String, delay: Duration = .zero, result: Result<[Song], Error>) {
        self.sourceID = sourceID
        self.delay = delay
        self.result = result
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func streamingURL(for path: String) async throws -> URL? { nil }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func imageURL(for path: String) async throws -> URL? { nil }

    func searchServerSongs(query: String, limit: Int) async throws -> [Song] {
        recordedQueries.append(query)
        if delay > .zero {
            try await Task.sleep(for: delay)
        }
        return try result.get()
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { storage = value }
    var value: T { lock.withLock { storage } }
    func withLock(_ body: (inout T) -> Void) { lock.withLock { body(&storage) } }
}

private final class SubsonicSearchStubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (Int, Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

    static func register(host: String, handler: @escaping Handler) {
        lock.withLock { handlers[host.lowercased()] = handler }
    }

    static func unregister(host: String) {
        lock.withLock { _ = handlers.removeValue(forKey: host.lowercased()) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host?.lowercased() else { return false }
        return lock.withLock { handlers[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host?.lowercased(),
              let handler = Self.lock.withLock({ Self.handlers[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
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
