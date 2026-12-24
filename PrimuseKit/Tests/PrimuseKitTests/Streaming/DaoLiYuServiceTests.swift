import Foundation
import Testing
@testable import PrimuseKit

@Test func daoLiYuProtocolBuildsNativeEndpointsAndOpaqueReferences() throws {
    let base = try #require(DaoLiYuAPIProtocol.serverBaseURL(
        host: "music.example.com",
        port: 8443,
        useSSL: true,
        basePath: "/music"
    ))
    #expect(base.absoluteString == "https://music.example.com:8443/music")

    let list = try #require(DaoLiYuAPIProtocol.endpointURL(
        serverBaseURL: base,
        path: "/tracks",
        queryItems: [
            URLQueryItem(name: "skip", value: "0"),
            URLQueryItem(name: "take", value: "100"),
        ]
    ))
    #expect(list.path == "/music/api/tracks")
    #expect(URLComponents(url: list, resolvingAgainstBaseURL: false)?.queryItems?.count == 2)

    let trackPath = DaoLiYuAPIProtocol.trackPath(id: "trk_123", fileExtension: "FLAC")
    #expect(trackPath == "/daoliyu/tracks/trk_123.flac")
    #expect(DaoLiYuAPIProtocol.trackID(from: trackPath) == "trk_123")
    #expect(DaoLiYuAPIProtocol.streamURL(serverBaseURL: base, trackID: "trk_123")?.path
        == "/music/api/tracks/trk_123/download")
    // 转义过的 id 段不再被转第二遍(`%20` 曾经变成 `%2520`)。
    #expect(DaoLiYuAPIProtocol.streamURL(serverBaseURL: base, trackID: "trk 1/2")?.absoluteString
        == "https://music.example.com:8443/music/api/tracks/trk%201%2F2/download")
}

@Test func daoLiYuTrackBuildsStableSongFromVNextPayload() throws {
    let json: [String: Any] = [
        "id": "trk_123",
        "title": "Connector Tone",
        "artist": ["id": "artist_1", "name": "Primuse QA"],
        "artistName": "Primuse QA",
        "album": [
            "id": "album_1",
            "title": "Validation",
            "albumArtist": "Various Artists",
        ],
        "filePath": "/data/music/tone.flac",
        "fileSize": 114_514,
        "fileFormat": "flac",
        "durationSeconds": 8.0,
        "bitrate": 115,
        "genres": [["id": "genre_1", "name": "Test"]],
        "createdAt": "2026-08-02T00:00:00.000Z",
        "updatedAt": "2026-08-02T00:01:00.000Z",
        "coverArtPath": "/data/music/cover.jpg",
        "lyricsSync": "[00:00.00]Connector",
    ]
    let base = try #require(URL(string: "https://music.example.com"))
    let track = try #require(DaoLiYuCatalogTrack(json: json))
    let first = try #require(track.makeSong(sourceID: "source-1", serverBaseURL: base))
    let second = try #require(track.makeSong(sourceID: "source-1", serverBaseURL: base))

    #expect(track.hasUsableCatalogTitle)
    #expect(first.id == second.id)
    #expect(first.title == "Connector Tone")
    #expect(first.artistName == "Primuse QA")
    #expect(first.albumTitle == "Validation")
    #expect(first.albumArtistName == "Various Artists")
    #expect(first.filePath == "/daoliyu/tracks/trk_123.flac")
    #expect(first.serverFilePath == "/data/music/tone.flac")
    #expect(first.fileFormat == .flac)
    #expect(first.duration == 8)
    #expect(first.bitRate == 115)
    #expect(first.genre == "Test")
    #expect(first.coverArtFileName == "https://music.example.com/api/cover?path=/data/music/cover.jpg")
    #expect(track.synchronizedLyrics == "[00:00.00]Connector")
}

@Test func daoLiYuKeepsEveryGenreFromTheGenreList() throws {
    let base = try #require(URL(string: "https://music.example.com"))
    func genre(_ extra: [String: Any]) throws -> String? {
        var json: [String: Any] = [
            "id": "trk_genres", "title": "Two Genres", "artistName": "Primuse QA",
            "filePath": "/data/music/two.flac", "fileFormat": "flac", "durationSeconds": 8.0,
        ]
        json.merge(extra) { _, new in new }
        let track = try #require(DaoLiYuCatalogTrack(json: json))
        return try #require(track.makeSong(sourceID: "source-1", serverBaseURL: base)).genre
    }
    #expect(try genre(["genre": "Rock", "genres": [["name": "Rock"], ["name": "Pop"]]]) == "Rock; Pop")
    #expect(try genre(["genres": ["J-Pop", "Vocaloid"]]) == "J-Pop; Vocaloid")
    #expect(try genre(["genre": "Rock, Live", "genres": [["name": "Rock, Live"]]]) == "Rock, Live")
    #expect(try genre(["genre": "Jazz"]) == "Jazz")
}

@Test func daoLiYuMissingAndPlaceholderTitlesNeedFileHeaderInspection() throws {
    for (index, title) in [nil, "", "Unknown", "未知标题"].enumerated() {
        var json: [String: Any] = ["id": "missing-title-\(index)"]
        if let title { json["title"] = title }
        let track = try #require(DaoLiYuCatalogTrack(json: json))
        #expect(!track.hasUsableCatalogTitle)
    }
}

/// 仅在 QA 环境变量齐全时运行；不会把局域网凭据写入源码或测试输出。
@Test func daoLiYuLiveConnectionWhenConfigured() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let rawURL = environment["PRIMUSE_DAOLIYU_QA_URL"],
          let url = URL(string: rawURL),
          let host = url.host,
          let username = environment["PRIMUSE_DAOLIYU_QA_USERNAME"],
          let password = environment["PRIMUSE_DAOLIYU_QA_PASSWORD"] else {
        return
    }
    let source = MusicSource(
        id: "daoliyu-live-qa",
        name: "Daoliyu Live QA",
        type: .daoliyu,
        host: host,
        port: url.port,
        useSsl: url.scheme == "https",
        username: username,
        basePath: url.path == "/" ? nil : url.path
    )
    let credential = SourceCredential(username: username, password: password)
    let client = DaoLiYuServiceClient(source: source, credential: credential)
    let total = try await client.validateConnection()
    #expect(total >= 1)

    let page = try await client.trackPage(skip: 0, take: min(max(total, 1), 500))
    let track = try #require(
        page.tracks.first(where: { $0.fileExtension?.lowercased() != "mp3" })
            ?? page.tracks.first
    )
    let base = try #require(DaoLiYuAPIProtocol.serverBaseURL(
        host: host,
        port: url.port,
        useSSL: url.scheme == "https",
        basePath: source.basePath
    ))
    let song = try #require(track.makeSong(sourceID: source.id, serverBaseURL: base))
    let prefix = try await client.fetchRange(trackPath: song.filePath, offset: 0, length: 2)
    #expect(prefix.count == 2)

    let resolved = try await client.resolvedStream(trackPath: song.filePath)
    #expect(resolved.url.path.hasSuffix("/api/tracks/\(track.id)/download"))
    #expect(resolved.headers["Authorization"]?.hasPrefix("Bearer ") == true)
}

@Test func daoLiYuClientUsesOriginalDownloadRouteForRangeAndCache() async throws {
    let recorder = DaoLiYuRequestRecorder()
    let temporaryURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("daoliyu-original-download.flac")
    let transport = DaoLiYuRequestTransport(
        data: { request in
            let path = try #require(request.url?.path)
            await recorder.recordData(path)
            let url = try #require(request.url)
            switch path {
            case "/api/auth/login":
                return (
                    Data(#"{"token":"TOKEN"}"#.utf8),
                    try #require(HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: ["Content-Type": "application/json"]
                    ))
                )
            case "/api/tracks/trk_123/download":
                return (
                    Data([0x66, 0x4C]),
                    try #require(HTTPURLResponse(
                        url: url,
                        statusCode: 206,
                        httpVersion: nil,
                        headerFields: [
                            "Content-Range": "bytes 0-1/2",
                            "Content-Length": "2",
                        ]
                    ))
                )
            default:
                throw URLError(.badServerResponse)
            }
        },
        download: { request in
            let path = try #require(request.url?.path)
            await recorder.recordDownload(path)
            let url = try #require(request.url)
            return (
                temporaryURL,
                try #require(HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "audio/flac"]
                ))
            )
        }
    )
    let client = DaoLiYuServiceClient(
        sourceID: "source-1",
        host: "music.example.com",
        port: nil,
        useSSL: true,
        basePath: nil,
        username: "qa@example.com",
        password: "password",
        transport: transport
    )
    let trackPath = DaoLiYuAPIProtocol.trackPath(id: "trk_123", fileExtension: "flac")

    let prefix = try await client.fetchRange(trackPath: trackPath, offset: 0, length: 2)
    let downloadedURL = try await client.downloadTrack(trackPath: trackPath)
    let requests = await recorder.snapshot()

    #expect(prefix == Data([0x66, 0x4C]))
    #expect(downloadedURL == temporaryURL)
    #expect(requests.data.contains("/api/tracks/trk_123/download"))
    #expect(requests.download == ["/api/tracks/trk_123/download"])
    #expect(!requests.data.contains(where: { $0.hasSuffix("/stream") }))
}

@Test func daoLiYuClientReportsPlaybackLikeTheWebClientAndRetriesOnExpiredToken() async throws {
    let recorder = DaoLiYuPlaybackReportRecorder()
    let transport = DaoLiYuRequestTransport(
        data: { request in
            let url = try #require(request.url)
            switch url.path {
            case "/api/auth/login":
                let token = await recorder.nextToken()
                return (
                    Data(#"{"token":"\#(token)"}"#.utf8),
                    try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                )
            case "/api/library/playback-history":
                let status = await recorder.recordReport(
                    method: request.httpMethod,
                    authorization: request.value(forHTTPHeaderField: "Authorization"),
                    contentType: request.value(forHTTPHeaderField: "Content-Type"),
                    body: request.httpBody
                )
                return (
                    Data(),
                    try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
                )
            default:
                throw URLError(.badServerResponse)
            }
        },
        download: { _ in throw URLError(.unsupportedURL) }
    )
    let client = DaoLiYuServiceClient(
        sourceID: "source-1",
        host: "music.example.com",
        port: nil,
        useSSL: true,
        basePath: nil,
        username: "qa@example.com",
        password: "password",
        transport: transport
    )
    let trackPath = DaoLiYuAPIProtocol.trackPath(id: "trk_123", fileExtension: "flac")

    try await client.reportPlayback(
        trackPath: trackPath,
        playedAt: Date(timeIntervalSince1970: 1_760_000_000.5)
    )
    let reports = await recorder.reports

    // 第一次带过期令牌被拒,重新登录后再报一次。
    #expect(reports.map(\.authorization) == ["Bearer TOKEN-1", "Bearer TOKEN-2"])
    let report = try #require(reports.last)
    #expect(report.method == "POST")
    #expect(report.contentType == "application/json")
    let body = try #require(report.body)
    let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: String])
    #expect(json == ["trackId": "trk_123", "playedAt": "2025-10-09T08:53:20.500Z"])
}

@Test func daoLiYuPlaybackReportSurfacesMissingEndpointOnOlderServers() async throws {
    let transport = DaoLiYuRequestTransport(
        data: { request in
            let url = try #require(request.url)
            let isLogin = url.path == "/api/auth/login"
            return (
                Data(isLogin ? #"{"token":"TOKEN"}"#.utf8 : #"404 page not found"#.utf8),
                try #require(HTTPURLResponse(
                    url: url,
                    statusCode: isLogin ? 200 : 404,
                    httpVersion: nil,
                    headerFields: nil
                ))
            )
        },
        download: { _ in throw URLError(.unsupportedURL) }
    )
    let client = DaoLiYuServiceClient(
        sourceID: "source-1",
        host: "music.example.com",
        port: nil,
        useSSL: true,
        basePath: nil,
        username: "qa@example.com",
        password: "password",
        transport: transport
    )
    let trackPath = DaoLiYuAPIProtocol.trackPath(id: "trk_123", fileExtension: "flac")

    await #expect(throws: DaoLiYuServiceError.badServerResponse(404)) {
        try await client.reportPlayback(trackPath: trackPath)
    }
}

/// 自己的歌单逐个读曲目 id:读不出 id 的条目让列表算作不完整,单份读不到只记进失败,不拖累别的歌单。
@Test func daoLiYuPlaylistSnapshotReadsOwnPlaylistsAndKeepsFailuresApart() async throws {
    let transport = DaoLiYuRequestTransport(
        data: { request in
            let url = try #require(request.url)
            let reply: (status: Int, body: String)
            switch url.path {
            case "/api/auth/login":
                reply = (200, #"{"token":"TOKEN"}"#)
            case "/api/playlists/web/mine":
                reply = (200, #"[{"id":"pl_1","name":"开车","userId":"u1"},{"id":"pl_2","name":"坏掉"},{"name":"没有 id"}]"#)
            case "/api/playlists/pl_1/track-ids":
                reply = (200, #"{"items":["trk_1","trk_2"],"total":2}"#)
            case "/api/playlists/pl_2/track-ids":
                reply = (500, "{}")
            case "/api/tracks/trk_1":
                reply = (200, #"{"id":"trk_1","title":"某首歌","artistName":"原唱","albumTitle":"专辑","durationSeconds":180}"#)
            case "/api/tracks/trk_2":
                reply = (404, "{}")
            default:
                throw URLError(.badServerResponse)
            }
            return (
                Data(reply.body.utf8),
                try #require(HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: nil))
            )
        },
        download: { _ in throw URLError(.unsupportedURL) }
    )
    let client = DaoLiYuServiceClient(
        sourceID: "source-1", host: "music.example.com", port: nil, useSSL: true, basePath: nil,
        username: "qa@example.com", password: "password", transport: transport
    )

    let snapshot = try await client.playlistSnapshot()
    let playlist = try #require(snapshot.playlists.first)
    #expect(playlist.trackIDs == ["trk_1", "trk_2"])
    #expect(playlist.tracks.map(\.externalID) == ["trk_1", "trk_2"])
    #expect(playlist.tracks[0].title == "某首歌")
    #expect(playlist.tracks[0].artists == ["原唱"])
    #expect(playlist.tracks[0].album == "专辑")
    #expect(playlist.tracks[0].duration == 180)
    #expect(playlist.tracks[1].title.isEmpty)
    #expect(snapshot.failedPlaylistIDs == ["pl_2"])
    #expect(!snapshot.isIndexComplete)
}

/// 批量加歌照网页端:POST `trackIds`,不带 `startOrder`;Go 版回 201 也算成功。
@Test func daoLiYuAddsTracksToPlaylistInOneBatch() async throws {
    let recorder = DaoLiYuPlaybackReportRecorder()
    let transport = DaoLiYuRequestTransport(
        data: { request in
            let url = try #require(request.url)
            switch url.path {
            case "/api/auth/login":
                return (
                    Data(#"{"token":"TOKEN"}"#.utf8),
                    try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                )
            case "/api/playlists/pl_1/tracks/batch":
                _ = await recorder.recordReport(
                    method: request.httpMethod,
                    authorization: request.value(forHTTPHeaderField: "Authorization"),
                    contentType: request.value(forHTTPHeaderField: "Content-Type"),
                    body: request.httpBody
                )
                return (
                    Data("[]".utf8),
                    try #require(HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: nil))
                )
            default:
                throw URLError(.badServerResponse)
            }
        },
        download: { _ in throw URLError(.unsupportedURL) }
    )
    let client = DaoLiYuServiceClient(
        sourceID: "source-1", host: "music.example.com", port: nil, useSSL: true, basePath: nil,
        username: "qa@example.com", password: "password", transport: transport
    )

    try await client.addTracks(["trk_1", "trk_2"], toPlaylist: "pl_1")
    let reports = await recorder.reports
    #expect(reports.count == 1)
    let report = try #require(reports.first)
    #expect(report.method == "POST")
    #expect(report.contentType == "application/json")
    let body = try #require(report.body)
    let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: [String]])
    #expect(json == ["trackIds": ["trk_1", "trk_2"]])
    await #expect(throws: (any Error).self) {
        try await client.addTracks([], toPlaylist: "pl_1")
    }
}

private actor DaoLiYuPlaybackReportRecorder {
    struct Report: Sendable {
        let method: String?
        let authorization: String?
        let contentType: String?
        let body: Data?
    }

    private var logins = 0
    private(set) var reports: [Report] = []

    func nextToken() -> String {
        logins += 1
        return "TOKEN-\(logins)"
    }

    /// 第一次上报回 401,模拟令牌过期。
    func recordReport(method: String?, authorization: String?, contentType: String?, body: Data?) -> Int {
        reports.append(Report(method: method, authorization: authorization, contentType: contentType, body: body))
        return reports.count == 1 ? 401 : 204
    }
}

private actor DaoLiYuRequestRecorder {
    private var dataPaths: [String] = []
    private var mediaDataPaths: [String] = []
    private var mediaDataAccepts: [String?] = []
    private var downloadPaths: [String] = []

    func recordData(_ path: String) {
        dataPaths.append(path)
    }

    func recordMediaData(_ path: String, accept: String?) {
        mediaDataPaths.append(path)
        mediaDataAccepts.append(accept)
    }

    func recordDownload(_ path: String) {
        downloadPaths.append(path)
    }

    func snapshot() -> (data: [String], mediaData: [String], mediaAccepts: [String?], download: [String]) {
        (dataPaths, mediaDataPaths, mediaDataAccepts, downloadPaths)
    }
}

/// C3:服务端把数写成字符串时,"NaN"、"Infinity"、"1e400" 不当成数 —— 以前时长成了 NaN(旧库整批写入失败),
/// 创建时间 "Infinity" 在算修订号时直接崩溃。
@Test func daoLiYuTreatsNonFiniteNumberStringsAsMissing() throws {
    let base = try #require(URL(string: "https://music.example.com"))
    for text in ["NaN", "nan", "Infinity", "-inf", "1e400"] {
        let json: [String: Any] = [
            "id": "trk_nonfinite", "title": "Odd Numbers", "artistName": "Primuse QA",
            "filePath": "/data/music/odd.flac", "fileFormat": "flac",
            "durationSeconds": text, "duration": text, "createdAt": text, "updatedAt": text,
        ]
        let track = try #require(DaoLiYuCatalogTrack(json: json))
        #expect(track.durationSeconds == 0, "\(text)")
        #expect(track.createdAt == nil && track.updatedAt == nil, "\(text)")
        let song = try #require(track.makeSong(sourceID: "source-1", serverBaseURL: base))
        #expect(song.duration == 0, "\(text)")
        #expect(song.lastModified == nil && song.serverDateAdded == nil, "\(text)")
    }
    let finite = try #require(DaoLiYuCatalogTrack(json: [
        "id": "trk_finite", "title": "Finite", "filePath": "/data/music/f.flac", "fileFormat": "flac",
        "durationSeconds": "241.5", "createdAt": "1754092800",
    ]))
    #expect(finite.durationSeconds == 241.5)
    #expect(finite.createdAt == Date(timeIntervalSince1970: 1_754_092_800))
}

@Test func daoLiYuClientSeparatesMediaRangeTransportAndPreservesTokenOnCrossOrigin403() async throws {
    let recorder = DaoLiYuRequestRecorder()
    let cdnURL = try #require(URL(string: "https://cdn.example.net/audio?signature=expired"))
    let transport = DaoLiYuRequestTransport(
        data: { request in
            let url = try #require(request.url)
            await recorder.recordData(url.path)
            switch url.path {
            case "/api/auth/login":
                return (
                    Data(#"{"token":"TOKEN"}"#.utf8),
                    try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                )
            case "/api/tracks":
                return (
                    Data(#"{"items":[],"total":0,"skip":0,"take":1}"#.utf8),
                    try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                )
            default:
                throw URLError(.badServerResponse)
            }
        },
        mediaData: { request in
            let url = try #require(request.url)
            await recorder.recordMediaData(url.path, accept: request.value(forHTTPHeaderField: "Accept"))
            if url.path == "/api/tracks/trk_cdn403/download" {
                return (
                    Data(),
                    try #require(HTTPURLResponse(url: cdnURL, statusCode: 403, httpVersion: nil, headerFields: nil))
                )
            }
            return (
                Data([0x66, 0x4C]),
                try #require(HTTPURLResponse(
                    url: cdnURL,
                    statusCode: 206,
                    httpVersion: nil,
                    headerFields: [
                        "Content-Range": "bytes 0-1/2",
                        "Content-Length": "2",
                    ]
                ))
            )
        },
        download: { _ in throw URLError(.unsupportedURL) }
    )
    let client = DaoLiYuServiceClient(
        sourceID: "source-1", host: "music.example.com", port: nil, useSSL: true, basePath: nil,
        username: "qa@example.com", password: "password", transport: transport
    )

    let total = try await client.validateConnection()
    #expect(total == 0)

    let bytes = try await client.fetchRange(
        trackPath: DaoLiYuAPIProtocol.trackPath(id: "trk_ok", fileExtension: "flac"),
        offset: 0,
        length: 2
    )
    #expect(bytes == Data([0x66, 0x4C]))

    await #expect(throws: DaoLiYuServiceError.badServerResponse(403)) {
        _ = try await client.fetchRange(
            trackPath: DaoLiYuAPIProtocol.trackPath(id: "trk_cdn403", fileExtension: "flac"),
            offset: 0,
            length: 2
        )
    }

    // 外链 403 不应清空道理鱼本源 token；后续 API 请求直接复用原 token，不重新登录。
    #expect(try await client.validateConnection() == 0)

    let snapshot = await recorder.snapshot()
    #expect(snapshot.data.filter { $0 == "/api/auth/login" }.count == 1)
    #expect(!snapshot.data.contains(where: { $0.hasSuffix("/download") }))
    #expect(snapshot.mediaData == ["/api/tracks/trk_ok/download", "/api/tracks/trk_cdn403/download"])
    #expect(snapshot.mediaAccepts == ["*/*", "*/*"])
}

/// 电视端自己建的会话:逐跳去掉登录头、把公网 http 直链升到 https,每一跳带同一个客户端标识。网盘拒绝
/// 或者没有回应都只重新要一次直链,不重新登录;说了限流的不追着要,道理鱼自己没有回应也不追问。
@Test func daoLiYuOwnSessionsKeepTheTokenAtTheServerAndAskForOneFreshLink() async throws {
    let run = UUID().uuidString.lowercased()
    let origin = "music-\(run).example"
    let expired = "expired-\(run).example"
    let healthy = "healthy-\(run).example"
    let busy = "busy-\(run).example"
    let silent = "silent-\(run).example"
    @Sendable func asked(_ id: String) -> Int {
        DaoLiYuRedirectProtocol.requests(host: origin).filter { $0.url?.path == "/api/tracks/\(id)/download" }.count
    }
    DaoLiYuRedirectProtocol.register(host: origin) { request in
        let path = request.url?.path ?? ""
        switch path {
        case "/api/auth/login":
            return (200, [:], Data(#"{"token":"TOKEN"}"#.utf8))
        case "/api/tracks/trk_ok/download":
            let location = asked("trk_ok") == 1 ? "http://\(expired):80/audio" : "https://\(healthy)/audio"
            return (302, ["Location": location], Data())
        case "/api/tracks/trk_busy/download":
            return (302, ["Location": "https://\(busy)/audio"], Data())
        case "/api/tracks/trk_file/download":
            return (302, ["Location": "https://\(asked("trk_file") == 1 ? expired : healthy)/audio"], Data())
        case "/api/tracks/trk_slow/download":
            return (302, ["Location": "https://\(asked("trk_slow") == 1 ? silent : healthy)/audio"], Data())
        case "/api/tracks/trk_silent/download":
            return (302, ["Location": "https://\(silent)/audio"], Data())
        case "/api/tracks/trk_down/download":
            return (0, [:], Data())
        default:
            return (302, ["Location": "https://\(expired)/audio"], Data())
        }
    }
    DaoLiYuRedirectProtocol.register(host: expired) { _ in (403, [:], Data()) }
    DaoLiYuRedirectProtocol.register(host: busy) { _ in (429, [:], Data()) }
    DaoLiYuRedirectProtocol.register(host: silent) { _ in (0, [:], Data()) }
    DaoLiYuRedirectProtocol.register(host: healthy) { _ in
        (206, ["Content-Range": "bytes 0-1/21", "Content-Length": "2"], Data([0x66, 0x4C]))
    }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [DaoLiYuRedirectProtocol.self]
    let session = URLSession(configuration: configuration)
    let mediaSession = DaoLiYuServiceClient.makeMediaSession(configuration: configuration)
    defer {
        session.invalidateAndCancel()
        mediaSession.invalidateAndCancel()
        for host in [origin, expired, healthy, busy, silent] { DaoLiYuRedirectProtocol.unregister(host: host) }
    }
    let client = DaoLiYuServiceClient(
        sourceID: "source-1", host: origin, port: nil, useSSL: true, basePath: nil,
        username: "qa@example.com", password: "password",
        transport: .urlSession(session, mediaSession: mediaSession)
    )

    let stream = try await client.resolvedStream(
        trackPath: DaoLiYuAPIProtocol.trackPath(id: "trk_ok", fileExtension: "flac")
    )
    #expect(stream.url.host == origin)
    #expect(stream.headers == ["Authorization": "Bearer TOKEN", "User-Agent": "Primuse/1.0"])
    let refused = DaoLiYuRedirectProtocol.requests(host: expired)
    #expect(refused.map { $0.url?.scheme } == ["https"])
    let outside = refused + DaoLiYuRedirectProtocol.requests(host: healthy)
    #expect(outside.count == 2)
    for request in outside {
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "Range") == "bytes=0-1")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Primuse/1.0")
    }

    await #expect(throws: DaoLiYuServiceError.badServerResponse(403)) {
        _ = try await client.resolvedStream(
            trackPath: DaoLiYuAPIProtocol.trackPath(id: "trk_gone", fileExtension: "flac")
        )
    }
    #expect(DaoLiYuRedirectProtocol.requests(host: expired).count == 3)
    await #expect(throws: DaoLiYuServiceError.badServerResponse(429)) {
        _ = try await client.resolvedStream(
            trackPath: DaoLiYuAPIProtocol.trackPath(id: "trk_busy", fileExtension: "flac")
        )
    }
    #expect(DaoLiYuRedirectProtocol.requests(host: busy).count == 1)

    let file = try await client.downloadTrack(trackPath: DaoLiYuAPIProtocol.trackPath(id: "trk_file", fileExtension: "flac"))
    #expect(try Data(contentsOf: file) == Data([0x66, 0x4C]))
    try? FileManager.default.removeItem(at: file)
    #expect(asked("trk_file") == 2)

    _ = try await client.resolvedStream(trackPath: DaoLiYuAPIProtocol.trackPath(id: "trk_slow", fileExtension: "flac"))
    #expect(asked("trk_slow") == 2)
    for (id, times) in [("trk_silent", 2), ("trk_down", 1)] {
        await #expect(throws: URLError.self) {
            _ = try await client.resolvedStream(trackPath: DaoLiYuAPIProtocol.trackPath(id: id, fileExtension: "flac"))
        }
        #expect(asked(id) == times)
    }
    let logins = DaoLiYuRedirectProtocol.requests(host: origin).filter { $0.url?.path == "/api/auth/login" }
    #expect(logins.count == 1)

    // 会话自己不跟跳转,每一跳才经得过上面那些规则。
    let delegate = try #require(mediaSession.delegate as? HTTPMediaRedirectStoppingDelegate)
    let url = try #require(URL(string: "https://\(origin)/api/tracks/trk_ok/download"))
    let redirect = try #require(HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: nil))
    let followed: URLRequest? = await withCheckedContinuation { continuation in
        delegate.urlSession(mediaSession, task: mediaSession.dataTask(with: url), willPerformHTTPRedirection: redirect,
                            newRequest: URLRequest(url: url)) { continuation.resume(returning: $0) }
    }
    #expect(followed == nil)
}

/// 302 照原样交回去,跟不跟、带什么头由外面逐跳决定。状态 0 表示这台主机一直没有回应。
private final class DaoLiYuRedirectProtocol: URLProtocol, @unchecked Sendable {
    typealias Reply = @Sendable (URLRequest) -> (Int, [String: String], Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [String: Reply] = [:]
    nonisolated(unsafe) private static var recorded: [String: [URLRequest]] = [:]

    static func register(host: String, reply: @escaping Reply) {
        lock.withLock { replies[host] = reply }
    }

    static func unregister(host: String) {
        lock.withLock {
            replies[host] = nil
            recorded[host] = nil
        }
    }

    static func requests(host: String) -> [URLRequest] {
        lock.withLock { recorded[host] ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let reply: Reply? = Self.lock.withLock {
            Self.recorded[host, default: []].append(request)
            return Self.replies[host]
        }
        guard let reply else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let (status, headers, body) = reply(request)
        guard status > 0 else {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
