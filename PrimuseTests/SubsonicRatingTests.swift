import Foundation
import PrimuseKit
import XCTest
import SwiftUI
import CoreGraphics
import ImageIO
@testable import Primuse

final class SubsonicRatingTests: XCTestCase {
    func testAdaptiveStreamURLsPreserveFormatAndBitrateOverHTTPAndHTTPS() async throws {
        for type in [MusicSourceType.subsonic, .navidrome, .airsonic, .gonic, .zspace] {
            for useSSL in [false, true] {
                let (source, session) = makeSource(RatingHTTPFixture(), useSSL: useSSL, type: type)
                defer { session.invalidateAndCancel() }
                for format in StreamTranscodeFormat.allCases {
                    for bitrate in [320, 192, 128] {
                        let resolved = try await source.streamingURL(for: "/songs/hires.flac", transcode: .transcode(bitRateKbps: bitrate, format: format))
                        let url = try XCTUnwrap(resolved)
                        let parameters = query(URLRequest(url: url))
                        XCTAssertEqual(url.scheme, useSSL ? "https" : "http")
                        XCTAssertEqual(url.path, "/rest/stream.view")
                        XCTAssertEqual(parameters["id"], "hires")
                        XCTAssertEqual(parameters["format"], format.rawValue)
                        XCTAssertEqual(parameters["maxBitRate"], String(bitrate))
                        XCTAssertEqual(parameters[SourceStreamQuery.transcoded], "1")
                        XCTAssertEqual(AdaptiveStreamQualityPolicy.plan(fromResolvedURL: url), .transcode(bitRateKbps: bitrate, format: format))
                    }
                }
                let original = try await source.streamingURL(for: "/songs/hires.flac", transcode: .original)
                let parameters = query(URLRequest(url: try XCTUnwrap(original)))
                XCTAssertEqual(parameters["format"], "raw")
                XCTAssertNil(parameters["maxBitRate"])
                XCTAssertNil(parameters[SourceStreamQuery.adaptive])
            }
        }
    }

    func testArtworkSizesKeepCurrentCredentialsAndServerCoverID() async throws {
        let fixture = RatingHTTPFixture()
        let (source, session) = makeSource(fixture)
        defer { session.invalidateAndCancel() }
        let coverID = "mf-chengdu_6ae41200"
        for reference in [
            "subsonic-cover/" + coverID,
            "https://old.invalid/rest/getCoverArt.view?id=\(coverID)&u=old&t=expired&s=old"
        ] {
            let thumbnail = try await source.imageURL(for: reference)
            let full = try await source.fullResolutionArtworkURL(for: reference)
            let original = try await source.originalArtworkURL(for: reference)
            let thumbnailQuery = query(URLRequest(url: try XCTUnwrap(thumbnail)))
            let fullQuery = query(URLRequest(url: try XCTUnwrap(full)))
            let originalQuery = query(URLRequest(url: try XCTUnwrap(original)))
            XCTAssertEqual(thumbnailQuery["size"], "480")
            XCTAssertEqual(fullQuery["size"], "1536")
            XCTAssertNil(originalQuery["size"])
            XCTAssertEqual(fullQuery["id"], coverID)
            XCTAssertEqual(fullQuery["u"], "qa")
            XCTAssertEqual(full?.host, thumbnail?.host)
            XCTAssertNotEqual(full?.host, "old.invalid")
            XCTAssertNotEqual(fullQuery["t"], "expired")
        }
    }

    func testSetAndClearUseOpaqueIDAndReadBackCurrentUserRating() async throws {
        let fixture = RatingHTTPFixture()
        let (source, session) = makeSource(fixture)
        defer { session.invalidateAndCancel() }
        let rated = try await source.setServerRating(itemID: "song.a-42", rating: 4)
        let cleared = try await source.setServerRating(itemID: "song.a-42", rating: nil)
        XCTAssertEqual(rated, 4)
        XCTAssertNil(cleared)
        let requests = fixture.requests
        XCTAssertEqual(requests.compactMap(\.url?.lastPathComponent), [
            "ping.view", "setRating.view", "getSong.view", "setRating.view", "getSong.view"
        ])
        let writes = requests.filter { $0.url?.lastPathComponent == "setRating.view" }
        XCTAssertEqual(writes.map { query($0)["rating"] }, ["4", "0"])
        for request in writes {
            XCTAssertEqual(query(request)["id"], "song.a-42")
            XCTAssertEqual(query(request)["c"], "Primuse")
            XCTAssertNotNil(query(request)["t"])
            XCTAssertNil(query(request)["albumId"])
            XCTAssertNil(query(request)["artistId"])
        }
    }

    func testInvalidRatingAndIDsNeverReachNetwork() async {
        let fixture = RatingHTTPFixture()
        let (source, session) = makeSource(fixture)
        defer { session.invalidateAndCancel() }
        for (id, rating) in [("song", 6), ("song", -1), ("song", 0), ("", 3), ("nested/song", 3), ("..", 3)] {
            do {
                _ = try await source.setServerRating(itemID: id, rating: rating)
                XCTFail("Expected invalid input to fail")
            } catch {}
        }
        XCTAssertTrue(fixture.requests.isEmpty)
    }

    func testHTTP200AuthenticationFailureIsNotSuccess() async {
        let fixture = RatingHTTPFixture(mode: .authenticationFailure)
        let (source, session) = makeSource(fixture)
        defer { session.invalidateAndCancel() }
        do {
            _ = try await source.setServerRating(itemID: "song", rating: 4)
            XCTFail("Expected authentication failure")
        } catch SourceError.authenticationFailed {} catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testMismatchedMissingAndInvalidReadbackNeverConfirm() async {
        for mode in [RatingHTTPFixture.Mode.mismatchedRating, .missingSong, .wrongSong, .invalidRating] {
            let fixture = RatingHTTPFixture(mode: mode)
            let (source, session) = makeSource(fixture)
            defer { session.invalidateAndCancel() }
            do {
                _ = try await source.setServerRating(itemID: "song", rating: 4)
                XCTFail("Expected readback failure for \(mode)")
            } catch {}
        }
    }

    func testAlbumRatingWritesAlbumIDAndReadsItBackFromTheAlbum() async throws {
        let fixture = RatingHTTPFixture()
        let (source, session) = makeSource(fixture)
        defer { session.invalidateAndCancel() }
        let rated = try await source.setServerAlbumRating(albumID: "al-1", rating: 5)
        XCTAssertEqual(rated, 5)
        XCTAssertEqual(fixture.requests.compactMap(\.url?.lastPathComponent), [
            "ping.view", "setRating.view", "getAlbum.view"
        ])
        let write = try XCTUnwrap(fixture.requests.first { $0.url?.lastPathComponent == "setRating.view" })
        XCTAssertEqual(query(write)["id"], "al-1")
        XCTAssertEqual(query(write)["rating"], "5")
    }

    func testRatedAlbumListComesFromHighestAndNeedsUserRatings() async throws {
        let fixture = RatingHTTPFixture()
        let (source, session) = makeSource(fixture)
        defer { session.invalidateAndCancel() }
        let rated = try await source.fetchRatedServerAlbums()
        XCTAssertEqual(rated, ["al-1": 4, "al-2": 5])
        let list = try XCTUnwrap(fixture.requests.first { $0.url?.lastPathComponent == "getAlbumList2.view" })
        XCTAssertEqual(query(list)["type"], "highest")

        // 列表不带 userRating 的服务器:说不清哪张评了几分,不能当成「都没评分」。
        let silent = RatingHTTPFixture(mode: .albumListWithoutRatings)
        let (silentSource, silentSession) = makeSource(silent)
        defer { silentSession.invalidateAndCancel() }
        let unknown = try await silentSource.fetchRatedServerAlbums()
        XCTAssertNil(unknown)
    }

    private func query(_ request: URLRequest) -> [String: String] {
        let items = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        return Dictionary(items.compactMap { item in item.value.map { (item.name, $0) } }, uniquingKeysWith: { _, rhs in rhs })
    }

    private func makeSource(_ fixture: RatingHTTPFixture, useSSL: Bool = true, type: MusicSourceType = .navidrome) -> (SubsonicSource, URLSession) {
        let host = "rating-\(UUID().uuidString.lowercased()).\(useSSL ? "invalid" : "local")"
        RatingHTTPProtocol.register(fixture, host: host)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RatingHTTPProtocol.self]
        let session = URLSession(configuration: configuration)
        let source = SubsonicSource(sourceID: host, sourceType: type, host: host, port: nil,
                                    useSsl: useSSL, basePath: nil, username: "qa", password: "qa", session: session)
        return (source, session)
    }
}

private final class RatingHTTPFixture: @unchecked Sendable {
    enum Mode {
        case success, authenticationFailure, mismatchedRating, missingSong, wrongSong, invalidRating
        case albumListWithoutRatings
    }
    let mode: Mode
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private var rating = 0
    var requests: [URLRequest] { lock.withLock { recorded } }
    init(mode: Mode = .success) { self.mode = mode }

    func response(_ request: URLRequest) -> Data {
        lock.withLock {
            recorded.append(request)
            let items = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
            func param(_ name: String) -> String? { items.first { $0.name == name }?.value }
            var body: [String: Any] = ["status": "ok"]
            switch request.url?.lastPathComponent {
            case "ping.view":
                body["type"] = "navidrome"
                body["openSubsonic"] = true
            case "setRating.view":
                if mode == .authenticationFailure {
                    body = ["status": "failed", "error": ["code": 40, "message": "Wrong credentials"]]
                } else { rating = Int(param("rating") ?? "") ?? 0 }
            case "getSong.view":
                if mode != .missingSong {
                    var song: [String: Any] = ["id": mode == .wrongSong ? "wrong" : (param("id") ?? "")]
                    if rating != 0 {
                        song["userRating"] = mode == .invalidRating ? 9 : (mode == .mismatchedRating ? 2 : rating)
                    }
                    // averageRating is not the authenticated user's personal score.
                    song["averageRating"] = 3.5
                    body["song"] = song
                }
            case "getAlbum.view":
                var album: [String: Any] = ["id": param("id") ?? ""]
                if rating != 0 { album["userRating"] = rating }
                body["album"] = album
            case "getAlbumList2.view":
                let albums: [[String: Any]]
                if mode == .albumListWithoutRatings {
                    albums = [["id": "al-1", "name": "One"]]
                } else if param("type") == "highest", (Int(param("offset") ?? "0") ?? 0) == 0 {
                    albums = [["id": "al-1", "userRating": 4], ["id": "al-2", "userRating": 5]]
                } else {
                    albums = []
                }
                body["albumList2"] = ["album": albums]
            default:
                body = ["status": "failed", "error": ["code": 70, "message": "Unknown method"]]
            }
            return try! JSONSerialization.data(withJSONObject: ["subsonic-response": body])
        }
    }
}

private final class RatingHTTPProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [String: RatingHTTPFixture] = [:]
    static func register(_ fixture: RatingHTTPFixture, host: String) { lock.withLock { fixtures[host] = fixture } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let fixture = Self.lock.withLock({ Self.fixtures[url.host ?? ""] }),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: fixture.response(request))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class AirsonicMetadataWritebackTests: XCTestCase {
    func testLegacyEditorUsesSeparateCookieSessionAndPreservesUneditedServerTags() async throws {
        let fixture = AirsonicTagHTTPFixture()
        let (source, session) = makeSource(fixture)
        defer { session.invalidateAndCancel(); AirsonicTagHTTPProtocol.remove(host: fixture.host) }
        var original = song(fixture)
        original.albumTitle = "Stale local album"
        var updated = original
        updated.title = "歌名\n&=+"
        updated.discNumber = 2
        let result = await source.writeScrapedMetadata(original: original, updated: updated, coverData: Data([1]), lyricsLines: nil, lyricsContent: nil)
        XCTAssertTrue(result.metadataWritten)
        XCTAssertTrue(result.errors.isEmpty, result.errors.description)
        XCTAssertEqual(result.fieldResults.first { $0.field == .title }?.disposition, .written)
        XCTAssertEqual(result.fieldResults.filter { if case .unsupported = $0.disposition { return true }; return false }.count, 2)
        XCTAssertEqual(fixture.written["title"] as? String, "歌名\n&=+")
        XCTAssertEqual(fixture.written["album"] as? String, "Fresh remote album")
        XCTAssertEqual(fixture.written["artist"] as? String, "Remote artist")
        XCTAssertTrue(fixture.problems.isEmpty, fixture.problems.description)
        XCTAssertEqual(fixture.mutationCount, 1)
    }

    func testAdvancedEditorUsesIndexCSRFAndTypedFieldsThenReadsBack() async {
        let fixture = AirsonicTagHTTPFixture(mode: .advanced)
        let (source, session) = makeSource(fixture)
        defer { session.invalidateAndCancel(); AirsonicTagHTTPProtocol.remove(host: fixture.host) }
        let original = song(fixture)
        var updated = original
        updated.title = "新版标题"
        updated.year = nil
        updated.trackNumber = 4
        let result = await source.writeScrapedMetadata(original: original, updated: updated, coverData: nil, lyricsLines: nil, lyricsContent: nil)
        XCTAssertTrue(result.metadataWritten)
        XCTAssertTrue(result.errors.isEmpty, result.errors.description)
        XCTAssertEqual(fixture.written["title"] as? String, "新版标题")
        XCTAssertEqual(fixture.written["track"] as? Int, 4)
        XCTAssertTrue(fixture.written["year"] is NSNull)
        XCTAssertEqual(result.fieldResults.filter { $0.disposition == .written }.count, 3)
        XCTAssertTrue(fixture.problems.isEmpty, fixture.problems.description)
    }

    func testPermissionLoginAndProtocolFailuresNeverClaimSuccess() async {
        for mode in [AirsonicTagHTTPFixture.Mode.denied, .loginFailure, .legacyError, .advancedError, .mismatchedReadback] {
            let fixture = AirsonicTagHTTPFixture(mode: mode)
            let (source, session) = makeSource(fixture)
            defer { session.invalidateAndCancel(); AirsonicTagHTTPProtocol.remove(host: fixture.host) }
            let original = song(fixture)
            var updated = original
            updated.title = "Edited title"
            let result = await source.writeScrapedMetadata(original: original, updated: updated, coverData: nil, lyricsLines: nil, lyricsContent: nil)
            XCTAssertFalse(result.metadataWritten, "\(mode)")
            XCTAssertFalse(result.errors.isEmpty, "\(mode)")
            XCTAssertFalse(result.fieldResults.contains { $0.disposition == .written }, "\(mode)")
            if mode == .denied || mode == .loginFailure { XCTAssertEqual(fixture.mutationCount, 0) }
        }
    }

    func testOtherSubsonicServersNeverReachNativeWriteEndpoints() async {
        for type in [MusicSourceType.navidrome, .gonic] {
            let fixture = AirsonicTagHTTPFixture()
            let (source, session) = makeSource(fixture, type: type)
            defer { session.invalidateAndCancel(); AirsonicTagHTTPProtocol.remove(host: fixture.host) }
            let original = song(fixture)
            var updated = original
            updated.title = "New title"
            let result = await source.writeScrapedMetadata(original: original, updated: updated, coverData: nil, lyricsLines: nil, lyricsContent: nil)
            XCTAssertFalse(result.metadataWritten)
            XCTAssertFalse(result.unsupported.isEmpty)
            XCTAssertEqual(fixture.requestCount, 0)
        }
    }

    func testGenericSubsonicSourceUsesDetectedAirsonicEditor() async {
        let fixture = AirsonicTagHTTPFixture()
        let (source, session) = makeSource(fixture, type: .subsonic)
        defer { session.invalidateAndCancel(); AirsonicTagHTTPProtocol.remove(host: fixture.host) }
        let original = song(fixture)
        var updated = original
        updated.title = "Generic source edit"
        let result = await source.writeScrapedMetadata(original: original, updated: updated, coverData: nil, lyricsLines: nil, lyricsContent: nil)
        XCTAssertEqual(result.fieldResults.first { $0.field == .title }?.disposition, .written)
        XCTAssertEqual(fixture.mutationCount, 1)
        XCTAssertTrue(fixture.problems.isEmpty, fixture.problems.description)
    }

    func testGenericSubsonicSourceRejectsDetectedNavidromeBeforeNativeLogin() async {
        let fixture = AirsonicTagHTTPFixture(mode: .navidrome)
        let (source, session) = makeSource(fixture, type: .subsonic)
        defer { session.invalidateAndCancel(); AirsonicTagHTTPProtocol.remove(host: fixture.host) }
        let original = song(fixture)
        var updated = original
        updated.title = "Edited title"
        let result = await source.writeScrapedMetadata(original: original, updated: updated, coverData: nil, lyricsLines: nil, lyricsContent: nil)
        XCTAssertFalse(result.metadataWritten)
        XCTAssertFalse(result.unsupported.isEmpty)
        XCTAssertEqual(fixture.requestCount, 1)
        XCTAssertEqual(fixture.mutationCount, 0)
    }

    func testNativeSubsonicEditorWritesAndReadsBackAllSixSupportedTags() async {
        let fixture = AirsonicTagHTTPFixture(mode: .subsonic)
        let (source, session) = makeSource(fixture, type: .subsonic)
        defer { session.invalidateAndCancel(); AirsonicTagHTTPProtocol.remove(host: fixture.host) }
        let original = song(fixture)
        var updated = original
        updated.title = "New title"
        updated.artistName = "New artist"
        updated.albumTitle = "New album"
        updated.genre = "Fiction"
        updated.year = 2026
        updated.trackNumber = 2
        let result = await TagMetadataWritebackCoordinator.write(mode: .serverAPI, connector: source,
            original: original, updated: updated, coverData: nil)
        XCTAssertEqual(result.fields.filter { $0.disposition == .written }.count, 6)
        XCTAssertNil(result.issueMessage)
        XCTAssertEqual(fixture.mutationCount, 1)
        XCTAssertTrue(fixture.problems.isEmpty, fixture.problems.description)
    }

    private func song(_ fixture: AirsonicTagHTTPFixture) -> Song {
        Song(id: "song", title: "Old title", albumTitle: "Fresh remote album", artistName: "Remote artist",
             trackNumber: 1, fileFormat: .mp3, filePath: "42.mp3", sourceID: fixture.host, fileSize: 100, year: 2020)
    }

    private func makeSource(_ fixture: AirsonicTagHTTPFixture, type: MusicSourceType = .airsonic) -> (SubsonicSource, URLSession) {
        AirsonicTagHTTPProtocol.register(fixture)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AirsonicTagHTTPProtocol.self]
        let session = URLSession(configuration: config)
        return (SubsonicSource(sourceID: fixture.host, sourceType: type, host: fixture.host, port: nil,
            useSsl: true, basePath: "/music", username: "editor", password: "中&=+", session: session), session)
    }
}

private final class AirsonicTagHTTPFixture: @unchecked Sendable {
    enum Mode { case legacy, advanced, subsonic, navidrome, denied, loginFailure, legacyError, advancedError, mismatchedReadback }
    let host = "airsonic-tags-\(UUID().uuidString.lowercased()).invalid"
    let mode: Mode
    private let lock = NSLock()
    private var edits: [String: Any] = [:]
    private var failures: [String] = []
    private var requests = 0
    private var mutations = 0
    private var polls = 0
    var written: [String: Any] { lock.withLock { edits } }
    var problems: [String] { lock.withLock { failures } }
    var requestCount: Int { lock.withLock { requests } }
    var mutationCount: Int { lock.withLock { mutations } }
    init(mode: Mode = .legacy) { self.mode = mode }

    func response(_ request: URLRequest) throws -> (Int, [String: String], Data) {
        try lock.withLock {
            requests += 1
            let path = request.url!.path
            func text(_ value: String, status: Int = 200, headers: [String: String] = [:]) -> (Int, [String: String], Data) { (status, headers, Data(value.utf8)) }
            func json(_ value: [String: Any]) throws -> (Int, [String: String], Data) {
                (200, ["Content-Type": "application/json"], try JSONSerialization.data(withJSONObject: ["subsonic-response": value]))
            }
            func require(_ condition: Bool, _ detail: String) { if !condition { failures.append(detail) } }
            if path.contains("/rest/") {
                switch request.url!.lastPathComponent {
                case "ping.view": return try json(mode == .subsonic ? ["status": "ok"] : ["status": "ok", "type": mode == .navidrome ? "navidrome" : "airsonic"])
                case "getUser.view": return try json(["status": "ok", "user": ["username": "editor", "coverArtRole": mode != .denied]])
                case "getSong.view":
                    var song: [String: Any] = ["id": "42", "title": "Old title", "artist": "Remote artist", "album": "Fresh remote album", "genre": "Rock", "year": 2020, "track": 1]
                    if !edits.isEmpty && mode != .mismatchedReadback { song.merge(edits, uniquingKeysWith: { _, new in new }) }
                    return try json(["status": "ok", "song": song])
                default: throw URLError(.badURL)
                }
            }
            let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
            if path == "/music/login" || path == "/music/login.view" || path == "/music/j_acegi_security_check" {
                if request.httpMethod == "GET" {
                    if mode == .subsonic {
                        require(path == "/music/login.view", "Native login route")
                        return text(#"<form action="/music/j_acegi_security_check" method="POST"><input name="j_username"><input name="j_password" type="password"></form>"#,
                            headers: ["Set-Cookie": "JSESSIONID=before-login; Path=/music; HttpOnly"])
                    }
                    return text(#"<form><input name="_csrf" type="hidden" value="login-csrf"/></form>"#, headers: ["Set-Cookie": "JSESSIONID=before-login; Path=/music; HttpOnly"])
                }
                let body = String(decoding: Self.body(request), as: UTF8.self)
                var components = URLComponents()
                components.percentEncodedQuery = body
                let fields = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
                require(cookie.contains("JSESSIONID=before-login"), "Missing pre-login cookie")
                require((mode == .subsonic || fields["_csrf"] == "login-csrf") && fields["j_password"] == "中&=+" && fields["j_username"] == "editor", "Login form encoding")
                if mode == .subsonic { require(path == "/music/j_acegi_security_check", "Native login submission route") }
                if mode == .loginFailure { return text("Forbidden", status: 403) }
                return text("", status: 302, headers: ["Set-Cookie": "JSESSIONID=authenticated; Path=/music; HttpOnly", "Location": "/music/index"])
            }
            require(cookie.contains("JSESSIONID=authenticated"), "Missing authenticated cookie at \(path)")
            switch path {
            case "/music/index": return text(#"var csrfheaderName = "X-CSRF-TOKEN"; var csrftoken = "index-csrf";"#)
            case "/music/editTags", "/music/editTags.view": return text(mode == .advanced || mode == .advancedError ? "top.StompClient.send('/app/tags/edit');" : "tagService.setTags(id,track,artist,album,title,year,genre);")
            case "/music/dwr/call/plaincall/__System.pageLoaded.dwr":
                require(String(decoding: Self.body(request), as: UTF8.self).contains("scriptSessionId=null\n"), "Missing DWR handshake")
                return text(#"dwr.engine.remote.handleNewScriptSession("script-session"); dwr.engine.remote.handleCallback("0","0",null);"#)
            case "/music/dwr/call/plaincall/tagService.setTags.dwr":
                mutations += 1
                let body = String(decoding: Self.body(request), as: UTF8.self)
                let fields = Dictionary(uniqueKeysWithValues: body.split(separator: "\n").map { line in
                    let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    return (String(pair[0]), String(pair[1]))
                })
                require(fields["httpSessionId"] == "authenticated" && fields["scriptSessionId"] == "script-session", "DWR session mismatch")
                require(fields["c0-param0"] == "number:42", "Wrong media ID")
                if mode == .legacyError { return text(#"dwr.engine.remote.handleException("1","0",{});"#) }
                func string(_ index: Int) -> String { String((fields["c0-param\(index)"] ?? "").dropFirst(7)).removingPercentEncoding ?? "" }
                edits = ["title": string(4), "artist": string(2), "album": string(3), "genre": string(6), "track": Int(string(1)).map { $0 as Any } ?? NSNull(), "year": Int(string(5)).map { $0 as Any } ?? NSNull()]
                return text(#"dwr.engine.remote.handleCallback("1","0","UPDATED");"#)
            default:
                guard path.hasPrefix("/music/websocket/000/") else { throw URLError(.badURL) }
                if path.hasSuffix("/xhr_send") {
                    let frames = try JSONSerialization.jsonObject(with: Self.body(request)) as! [String]
                    for frame in frames {
                        let decoded = try AirsonicTagEditingProtocol.stompResponse(frame)
                        if decoded.command == "CONNECT" { require(decoded.headers["X-CSRF-TOKEN"] == "index-csrf", "Wrong STOMP CSRF") }
                        if decoded.command == "SUBSCRIBE" { require(decoded.headers["destination"] == "/user/queue/tags/edit", "Wrong result subscription") }
                        if decoded.command == "SEND" {
                            mutations += 1
                            require(decoded.headers["destination"] == "/app/tags/edit", "Wrong mutation destination")
                            edits = try JSONSerialization.jsonObject(with: Data(decoded.body.utf8)) as! [String: Any]
                            require(edits["mediaFileId"] as? Int == 42, "Wrong Advanced media ID")
                        }
                    }
                    return text("", status: 204)
                }
                polls += 1
                if polls == 1 { return text("o\n") }
                let frame: String
                if polls == 2 { frame = "CONNECTED\nversion:1.2\n\n\0" }
                else if mode == .advancedError { frame = "ERROR\n\nDenied\0" }
                else { frame = "MESSAGE\nsubscription:primuse-tags\ncontent-type:text/plain\n\nUPDATED\0" }
                return text("a" + String(decoding: try JSONSerialization.data(withJSONObject: [frame]), as: UTF8.self) + "\n")
            }
        }
    }

    private static func body(_ request: URLRequest) -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            result.append(buffer, count: count)
        }
        return result
    }
}

private final class AirsonicTagHTTPProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [String: AirsonicTagHTTPFixture] = [:]
    static func register(_ fixture: AirsonicTagHTTPFixture) { lock.withLock { fixtures[fixture.host] = fixture } }
    static func remove(host: String) { _ = lock.withLock { fixtures.removeValue(forKey: host) } }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasPrefix("airsonic-tags-") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let fixture = Self.lock.withLock({ Self.fixtures[url.host ?? ""] }) else { return }
        do {
            let (status, headers, data) = try fixture.response(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

@MainActor
final class SubsonicArtistArtworkTests: XCTestCase {
    func testLiveNavidromeArtworkKeepsDistinctArtistIdentities() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["PRIMUSE_QA_ARTIST_SERVER"] == "1" else {
            throw XCTSkip("Requires the isolated local Navidrome artist fixture")
        }
        let username = try XCTUnwrap(environment["PRIMUSE_QA_ARTIST_USERNAME"])
        let password = try XCTUnwrap(environment["PRIMUSE_QA_ARTIST_PASSWORD"])
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let connector = SubsonicSource(
            sourceID: UUID().uuidString, sourceType: .navidrome, host: "127.0.0.1",
            port: 14536, useSsl: false, basePath: nil, username: username, password: password, session: session
        )
        var songs: [String: Song] = [:]
        for try await scanned in try await connector.scanSongs(from: "/") {
            songs[scanned.song.title] = scanned.song
        }
        let english = try XCTUnwrap(songs["English"])
        let chinese = try XCTUnwrap(songs["Chinese"])
        let mixed = try XCTUnwrap(songs["Mixed"])
        XCTAssertEqual(english.artistName, "Tsai Chin")
        XCTAssertEqual(chinese.artistName, "蔡琴")
        XCTAssertEqual(mixed.artistName, "蔡琴")
        XCTAssertEqual(mixed.albumArtistName, "Tsai Chin")
        let englishRef = try XCTUnwrap(english.artistArtworkFileName)
        let chineseRef = try XCTUnwrap(chinese.artistArtworkFileName)
        XCTAssertNotEqual(englishRef, chineseRef)
        XCTAssertEqual(mixed.artistArtworkFileName, chineseRef)
        let photo = try await connector.fetchArtworkData(for: englishRef, maximumBytes: 8_388_608, purpose: .thumbnail)
        let missing = try await connector.imageURL(for: chineseRef)
        XCTAssertGreaterThan(try XCTUnwrap(photo).count, 1_024)
        XCTAssertEqual(photo?.prefix(2), Data([0xff, 0xd8]))
        XCTAssertNil(missing)
        let artist = Artist(id: "local-chinese", name: "蔡琴", thumbnailPath: SourceOwnedArtworkReference.make(
            sourceID: await connector.sourceID, reference: chineseRef
        ))
        let contextual = try XCTUnwrap(SubsonicArtistArtworkRequest.contextualReference(artist: artist, song: mixed))
        let owned = try XCTUnwrap(SourceOwnedArtworkReference.resolve(contextual))
        let fallback = try await connector.fetchArtworkData(for: owned.reference, maximumBytes: 8_388_608, purpose: .thumbnail)
        XCTAssertEqual(fallback, photo)
        let placeholder = try await connector.fetchArtworkData(for: chineseRef, maximumBytes: 8_388_608, purpose: .thumbnail)
        XCTAssertNil(placeholder)
        await connector.disconnect()
    }
}

@MainActor
final class SubsonicArtistArtworkRecoveryTests: XCTestCase {
    func testPrimaryImageWinsWithoutBorrowingAnotherArtist() async throws {
        let fixture = try ArtistArtworkFixture(mode: .primary)
        let connector = source(fixture)
        let data = try await connector.fetchArtworkData(for: request(), maximumBytes: 1_048_576, purpose: .thumbnail)
        XCTAssertEqual(data, fixture.photo)
        XCTAssertFalse(fixture.paths.contains("getSong.view"))
        await connector.disconnect()
    }

    func testArtistDetailRequestsFullPixelsWithoutInflatingListRequests() async throws {
        for mode in [ArtistArtworkFixture.Mode.primary, .cold, .alias] {
            let fixture = try ArtistArtworkFixture(mode: mode)
            let connector = source(fixture)
            _ = try await connector.fetchArtworkData(for: request(), maximumBytes: 1_048_576, purpose: .thumbnail)
            XCTAssertTrue(fixture.imageSizes.allSatisfy { $0 == "480" })
            let before = fixture.imageSizes.count
            _ = try await connector.fetchArtworkData(for: request(), maximumBytes: 1_048_576, purpose: .fullResolution)
            let fullRequests = fixture.imageSizes.dropFirst(before)
            XCTAssertFalse(fullRequests.isEmpty)
            XCTAssertTrue(fullRequests.allSatisfy { $0 == "1536" }, "Wrong detail requests: \(fullRequests)")
            await connector.disconnect()
        }
    }

    func testKnownSmallArtistImageIsOnlyAThumbnailFallback() async throws {
        let fixture = try ArtistArtworkFixture(mode: .smallInfo)
        let connector = source(fixture)
        let full = try await connector.fetchArtworkData(for: "subsonic-artist/chinese",
            maximumBytes: 1_048_576, purpose: .fullResolution)
        XCTAssertNil(full)
        XCTAssertFalse(fixture.paths.contains("small"))
        let thumbnail = try await connector.fetchArtworkData(for: "subsonic-artist/chinese",
            maximumBytes: 1_048_576, purpose: .thumbnail)
        XCTAssertEqual(thumbnail, fixture.photo)
        XCTAssertTrue(fixture.paths.contains("small"))
        await connector.disconnect()
    }

    func testMissingPrimaryUsesVerifiedSingleAlbumArtist() async throws {
        let fixture = try ArtistArtworkFixture(mode: .alias)
        let connector = source(fixture)
        let data = try await connector.fetchArtworkData(for: request(), maximumBytes: 1_048_576, purpose: .thumbnail)
        XCTAssertEqual(data, fixture.photo)
        XCTAssertTrue(fixture.paths.contains("getAlbum.view"))
        await connector.disconnect()
    }

    func testCompilationCollaborationAndUnrelatedSongsDoNotBorrowArtistImage() async throws {
        for mode in [ArtistArtworkFixture.Mode.compilation, .collaboration, .unrelated, .mixedAlbum] {
            let fixture = try ArtistArtworkFixture(mode: mode)
            let connector = source(fixture)
            let data = try await connector.fetchArtworkData(for: request(), maximumBytes: 1_048_576, purpose: .thumbnail)
            XCTAssertNil(data, "Unexpected artwork for \(mode)")
            XCTAssertFalse(fixture.imageIDs.contains("english"))
            await connector.disconnect()
        }
    }

    func testMissingFieldsAndBrokenCoverHaveImageFallbacks() async throws {
        for mode in [ArtistArtworkFixture.Mode.cold, .info, .broken] {
            let fixture = try ArtistArtworkFixture(mode: mode)
            let connector = source(fixture)
            let data = try await connector.fetchArtworkData(for: "subsonic-artist/chinese", maximumBytes: 1_048_576, purpose: .thumbnail)
            XCTAssertEqual(data, fixture.photo)
            await connector.disconnect()
        }
    }

    func testAlbumOnlyArtistResolvesItsOwnServerID() async throws {
        let fixture = try ArtistArtworkFixture(mode: .alias)
        let connector = source(fixture)
        let reference = try XCTUnwrap(SubsonicArtistArtworkRequest(
            artistID: nil, artistName: "Tsai Yangqin", songPath: "/songs/mixed.mp3"
        ).reference)
        let data = try await connector.fetchArtworkData(for: reference, maximumBytes: 1_048_576, purpose: .thumbnail)
        XCTAssertEqual(data, fixture.photo)
        XCTAssertEqual(fixture.imageIDs, ["english"])
        await connector.disconnect()
    }

    func testDefaultStarIsRejectedAcrossImageEncodingWithoutRejectingOtherPictures() throws {
        let fixture = try ArtistArtworkFixture(mode: .alias)
        XCTAssertTrue(SourceArtworkDataValidator.isDefaultArtistPlaceholder(ArtistArtworkFixture.star))
        let imageSource = try XCTUnwrap(CGImageSourceCreateWithData(ArtistArtworkFixture.star as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
        for quality in [0.4, 0.8] {
            let data = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            XCTAssertTrue(SourceArtworkDataValidator.isDefaultArtistPlaceholder(data as Data))
        }
        XCTAssertFalse(SourceArtworkDataValidator.isDefaultArtistPlaceholder(fixture.photo))
        XCTAssertFalse(SourceArtworkDataValidator.isDefaultArtistPlaceholder(Data("not an image".utf8)))
    }

    func testServerCacheExpiresAndRevalidationRefreshesUnchangedBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MetadataAssetStore(storageDirectory: root)
        let bytes = try ArtistArtworkFixture(mode: .primary).photo
        let stored = await store.storeArtistImage(bytes, forArtistID: "server-test")
        let name = try XCTUnwrap(stored)
        let url = root.appendingPathComponent("artwork/artist/" + name)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -86_400)], ofItemAtPath: url.path)
        let expired = await store.cachedArtistImage(forArtistID: "server-test", maximumAge: 21_600)
        let manual = await store.cachedArtistImage(forArtistID: "server-test")
        XCTAssertNil(expired)
        XCTAssertEqual(manual, bytes)
        _ = await store.storeArtistImage(bytes, forArtistID: "server-test")
        let renewed = await store.cachedArtistImage(forArtistID: "server-test", maximumAge: 21_600)
        XCTAssertEqual(renewed, bytes)
    }

    func testContextUsesMatchingSourceAndInvalidatesLegacyCache() throws {
        let reference = try XCTUnwrap(SourceOwnedArtworkReference.make(sourceID: "s", reference: "subsonic-artist/chinese"))
        let artist = Artist(id: "local", name: "蔡样琴", thumbnailPath: reference)
        var song = Song(id: "song", title: "song", fileFormat: .mp3, filePath: "/songs/song.mp3", sourceID: "s")
        song.artistArtworkFileName = "subsonic-artist/chinese"
        let enriched = try XCTUnwrap(SubsonicArtistArtworkRequest.contextualReference(artist: artist, song: song))
        let owned = try XCTUnwrap(SourceOwnedArtworkReference.resolve(enriched))
        XCTAssertEqual(SubsonicArtistArtworkRequest.resolve(owned.reference)?.artistID, "chinese")
        XCTAssertEqual(SubsonicArtistArtworkRequest.resolve(owned.reference)?.songPath, song.filePath)
        XCTAssertNotEqual(SubsonicArtistArtworkRequest.cacheID(artistID: artist.id, reference: enriched), artist.id + "\u{1F}" + reference)
        XCTAssertNotEqual(SubsonicArtistArtworkRequest.refreshToken(reference: enriched, now: Date(timeIntervalSince1970: 0)),
                          SubsonicArtistArtworkRequest.refreshToken(reference: enriched, now: Date(timeIntervalSince1970: 21_600)))
        song.sourceID = "other"
        XCTAssertEqual(SubsonicArtistArtworkRequest.contextualReference(artist: artist, song: song), reference)
    }

    private func request() -> String {
        SubsonicArtistArtworkRequest(artistID: "chinese", artistName: "蔡样琴", songPath: "/songs/mixed.mp3").reference!
    }

    private func source(_ fixture: ArtistArtworkFixture) -> SubsonicSource {
        ArtistArtworkProtocol.register(fixture)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ArtistArtworkProtocol.self]
        return SubsonicSource(sourceID: fixture.host, sourceType: .navidrome, host: fixture.host,
            port: nil, useSsl: true, basePath: nil, username: "qa", password: "qa", session: URLSession(configuration: configuration))
    }
}

private final class ArtistArtworkFixture: @unchecked Sendable {
    enum Mode { case primary, alias, compilation, collaboration, unrelated, mixedAlbum, cold, info, smallInfo, broken }
    let mode: Mode
    let host = "artist-" + UUID().uuidString.lowercased() + ".invalid"
    let photo: Data
    private let lock = NSLock()
    private var recordedPaths: [String] = []
    private var recordedImageIDs: [String] = []
    private var recordedImageSizes: [String] = []
    var imageSizes: [String] { lock.withLock { recordedImageSizes } }
    var paths: [String] { lock.withLock { recordedPaths } }
    var imageIDs: [String] { lock.withLock { recordedImageIDs } }
    static let star = Data(base64Encoded: "UklGRhoCAABXRUJQVlA4IA4CAACQJwCdASosASwBPlEmkkajoiGhIrCYiHAKCWlu4XYBG/OHo3T52aYAUCQEgJASAkBICQEgJASAkBICQEgJASAkBICQEgI/RnpUoKRArX5cS4lnieXz2JER/wmkw8S4lxLRNVp/Z/hv0n8+a/LiXEuJDSopmxP5wF0WCRjrHWLBTcmltiCJyL2jvgqzeOsJzjmoRPIBTSVhGLIt4Ns9WUlxLiPD3I0JcFLJcR5aSh9hbzwAoEfaECxoC9QvEuJcR8dec3NBX2oJ+WpyyXEuJcIK9oI+8LnqMDdGWzPvC6J9uy3uA7p5c/GzVK+FlW27M+8LM/OXmzBzxahSxYvwAmEYWWUqG0HxtCQEgIwia1MgK8UoeKGulX87LnTqUP0p3R+JcS4l1NCQEgJASAkBICQEgJASAkBICQEgJASAkBICQEgJAR+AAP7/uxAAEBoF5HMK7FSIWLuyfH0ZrT/1nTA5pTUt/X9cAWesMYoWJPo/E6b9WCmelO0rNp+OH6f7qh99s6E6+XVETeYumt0xZ8w8Vij6fqFlnSnahtY1d2vxfqMwY0EDztCmFWhHZOLWHdTSV7e4/k14wThpM5vYMacfKNVsCKkeOBXwJ/KhKTDkMBkYdMe/COwSe9Pz58Xyr9F02CbC8wfegSKgkZZw7DweKiCo4aFOBX1Bhg4j63TOP7ha//496+yfNQAAAAAA")!

    init(mode: Mode) throws {
        self.mode = mode
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.15, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        photo = data as Data
    }

    func response(_ request: URLRequest) throws -> (Int, String, Data) {
        let url = try XCTUnwrap(request.url)
        let method = url.lastPathComponent
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let id = query.first { $0.name == "id" }?.value ?? ""
        lock.withLock { recordedPaths.append(method) }
        if url.path.hasPrefix("/image/") { return (200, "image/png", photo) }
        if method == "getCoverArt.view" {
            lock.withLock {
                recordedImageIDs.append(id)
                recordedImageSizes.append(query.first { $0.name == "size" }?.value ?? "")
            }
            if mode == .broken && id == "chinese" { return (404, "text/plain", Data()) }
            let real = id == "english" || mode == .primary || (mode == .cold && id == "ar-chinese")
            return (200, real ? "image/png" : "image/webp", real ? photo : Self.star)
        }
        var body: [String: Any] = ["status": "ok", "version": "1.16.1", "type": "navidrome"]
        let artist: [String: Any] = ["id": "chinese", "name": "蔡样琴"]
        var song: [String: Any] = ["id": "mixed", "artistId": "chinese", "artists": [artist],
            "albumArtists": [["id": "english", "name": "Tsai Yangqin"]], "albumId": "album"]
        if mode == .collaboration { song["artists"] = [artist, ["id": "guest", "name": "Guest"]] }
        if mode == .unrelated { song["artists"] = [["id": "unrelated", "name": "Other"]] }
        switch method {
        case "getArtist.view":
            var result: [String: Any] = ["id": id, "name": id == "english" ? "Tsai Yangqin" : "蔡样琴"]
            if mode != .cold && mode != .info && mode != .smallInfo { result["coverArt"] = id }
            if mode == .broken { result["artistImageUrl"] = "https://\(host)/image/photo" }
            body["artist"] = result
        case "getArtistInfo2.view":
            body["artistInfo2"] = mode == .info ? ["largeImageUrl": "https://\(host)/image/photo"]
                : mode == .smallInfo ? ["smallImageUrl": "https://\(host)/image/small"] : [:]
        case "getSong.view": body["song"] = song
        case "getAlbum.view":
            var songs = [song]
            if mode == .mixedAlbum { songs.append(["id": "other", "artists": [["id": "other", "name": "Other"]]]) }
            body["album"] = ["id": "album", "artistId": "english", "isCompilation": mode == .compilation, "song": songs]
        default: break
        }
        return (200, "application/json", try JSONSerialization.data(withJSONObject: ["subsonic-response": body]))
    }
}

private final class ArtistArtworkProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [String: ArtistArtworkFixture] = [:]
    static func register(_ fixture: ArtistArtworkFixture) { lock.withLock { fixtures[fixture.host] = fixture } }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasPrefix("artist-") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let fixture = Self.lock.withLock({ Self.fixtures[url.host ?? ""] }) else { return }
        do {
            let (status, type, data) = try fixture.response(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": type])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

@MainActor
final class ServerPlaylistDescriptionTests: XCTestCase {
    func testLiveNavidromeDescriptionRoundTrip() async throws {
        guard ProcessInfo.processInfo.environment["PRIMUSE_QA_PLAYLIST_SERVER"] == "1" else {
            throw XCTSkip("Requires the isolated local Navidrome QA server")
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (credentials, _) = try await session.data(from: URL(string: "http://127.0.0.1:14537/bootstrap")!)
        let account = try JSONDecoder().decode([String: String].self, from: credentials)
        let username = try XCTUnwrap(account["username"])
        let password = try XCTUnwrap(account["password"])
        let sourceID = UUID().uuidString
        let connector = SubsonicSource(sourceID: sourceID, sourceType: .navidrome, host: "127.0.0.1",
            port: 14536, useSsl: false, basePath: nil, username: username, password: password, session: session)
        let source = MusicSource(id: sourceID, name: "Navidrome QA", type: .navidrome, host: "127.0.0.1",
                                 port: 14536, useSsl: false,
                                 connectionConfiguration: SourceConnectionConfiguration(
                                    localEndpoint: SourceConnectionEndpoint(host: "127.0.0.1", port: 14536, useSsl: false),
                                    publicEndpoint: SourceConnectionEndpoint(host: "localhost", port: 14536, useSsl: false)))
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = MusicLibrary(storageDirectory: root)
        let sources = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        sources.add(source)
        func api(_ method: String, _ items: [URLQueryItem]) async throws -> [String: Any] {
            var url = URLComponents(string: "http://127.0.0.1:14536/rest/\(method).view")!
            url.queryItems = [URLQueryItem(name: "u", value: username), URLQueryItem(name: "p", value: password),
                URLQueryItem(name: "v", value: "1.16.1"), URLQueryItem(name: "c", value: "Primuse-QA"),
                URLQueryItem(name: "f", value: "json")] + items
            let data: Data
            do { (data, _) = try await session.data(from: FormSafeQueryURLBuilder.url(from: url)!) }
            catch { throw URLError(.cannotConnectToHost) }
            let response = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["subsonic-response"] as? [String: Any]
            guard let response, response["status"] as? String == "ok" else { throw URLError(.badServerResponse) }
            return response
        }
        let created = try await connector.createServerPlaylist(named: "Primuse 简介 QA " + String(UUID().uuidString.prefix(8)))
        do {
            let id = ServerPlaylistIdentity.playlistID(sourceID: sourceID, serverPlaylistID: created.id)
            _ = try await api("updatePlaylist", [URLQueryItem(name: "playlistId", value: created.id),
                URLQueryItem(name: "comment", value: "服务器修改\n中文 & + =")])
            _ = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            XCTAssertEqual(library.playlist(id: id)?.descriptionText, "服务器修改\n中文 & + =")
            let playlist = try XCTUnwrap(library.playlist(id: id))
            try await capturePlaylist(playlist, library: library, manager: manager, sources: sources)
            try await PlaylistDescriptionService.save("App 修改\n保留换行 & + =", playlist: playlist,
                library: library, sourcesStore: sources, sourceManager: manager)
            let server = try await api("getPlaylist", [URLQueryItem(name: "id", value: created.id)])
            XCTAssertEqual((server["playlist"] as? [String: Any])?["comment"] as? String, "App 修改\n保留换行 & + =")
            try await PlaylistDescriptionService.save("", playlist: playlist, library: library,
                sourcesStore: sources, sourceManager: manager)
            XCTAssertEqual(library.playlist(id: id)?.descriptionText, "")
            _ = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library)
            XCTAssertEqual(library.playlist(id: id)?.descriptionText, "")
            _ = try await api("deletePlaylist", [URLQueryItem(name: "id", value: created.id)])
            await connector.disconnect()
        } catch {
            _ = try? await api("deletePlaylist", [URLQueryItem(name: "id", value: created.id)])
            await connector.disconnect()
            throw error
        }
    }

    private func capturePlaylist(_ playlist: Playlist, library: MusicLibrary,
                                 manager: SourceManager, sources: SourcesStore) async throws {
        let services = AppServices.shared
        let player = services.playerService
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView:
            NavigationStack { PlaylistDetailView(playlist: playlist) }
                .environment(player).environment(library).environment(manager).environment(sources)
                .environment(services.metadataBackfill).environment(services.scraperService)
                .environment(services.scraperSettingsStore).environment(services.themeService)
                .environment(services.coverTintProvider).environment(services.playbackSettingsStore)
                .environment(services.scanService).environment(services.appleMusic).environment(services.dlnaRenderer)
                .environment(services.audioCacheSync).environment(services.batchRemoval)
                .environment(services.duplicateCleanup).environment(services.serverListeningStats)
                .environment(services.serverCatalogAutoRefresh).environment(services.cloudSync)
                .environment(services.appleMusicLibrary).environment(services.musicIntelligence)
                .environment(services.radioStationsStore).environment(services.updateChecker)
                .environment(player.audioEngine).environment(player.equalizerService)
                .environment(player.audioEffectsService).environment(services.visualizer))
        window.windowLevel = .alert
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            original?.makeKeyAndVisible()
        }
        try await Task.sleep(for: .seconds(2))
        let screenshot = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: screenshot)
        attachment.name = "navidrome-playlist-description"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testSubsonicFamilyImportsUpdatesAndClearsOnlyComment() async throws {
        for type: MusicSourceType in [.navidrome, .subsonic, .airsonic, .gonic, .zspace] {
            let fixture = PlaylistDescriptionHTTPFixture()
            let (source, session) = makeSource(fixture, type: type)
            defer { session.invalidateAndCancel() }
            let before = try await source.fetchServerPlaylists()
            XCTAssertEqual(before.playlists.first?.descriptionText, "服务器简介")
            let text = "第一行 & = +\n第二行"
            let updated = try await source.updateServerPlaylistDescription(id: "list.a-42", description: text)
            XCTAssertEqual(updated.descriptionText, text)
            XCTAssertEqual(updated.trackIDs, ["song.a-1", "song.a-2"])
            let cleared = try await source.updateServerPlaylistDescription(id: "list.a-42", description: "")
            XCTAssertEqual(cleared.descriptionText, "")
            let writes = fixture.requests.filter { $0.url?.lastPathComponent == "updatePlaylist.view" }
            XCTAssertEqual(writes.count, 2)
            XCTAssertEqual(fixture.query(writes[0])["comment"], text)
            XCTAssertEqual(fixture.query(writes[1])["comment"], "")
            for request in writes {
                let query = fixture.query(request)
                XCTAssertEqual(query["playlistId"], "list.a-42")
                for key in ["name", "public", "songIdToAdd", "songIndexToRemove"] { XCTAssertNil(query[key]) }
            }
        }
    }

    func testFailedOrUnconfirmedWritesDoNotReportSuccess() async throws {
        for mode in [PlaylistDescriptionHTTPFixture.Mode.rejected, .mismatch, .readOnly, .smart] {
            let fixture = PlaylistDescriptionHTTPFixture(mode: mode)
            let (source, session) = makeSource(fixture)
            defer { session.invalidateAndCancel() }
            do {
                _ = try await source.updateServerPlaylistDescription(id: "list.a-42", description: "Changed")
                XCTFail("Expected failure for \(mode)")
            } catch {}
            if mode == .readOnly || mode == .smart {
                XCTAssertFalse(fixture.requests.contains { $0.url?.lastPathComponent == "updatePlaylist.view" })
            }
        }
    }

    func testRemovalUsesEveryRemoteOccurrenceAndVerifiesTheRemainingOrder() async throws {
        let fixture = PlaylistDescriptionHTTPFixture(mode: .duplicateRows)
        let (connector, session) = makeSource(fixture)
        defer { session.invalidateAndCancel() }
        let result = try await connector.removeFromServerPlaylist(id: "list.a-42", itemIDs: ["target"])
        guard case .updated(let playlist) = result else { return XCTFail("Expected confirmed update") }
        XCTAssertEqual(playlist.trackIDs, ["unmatched", "other"])
        let write = try XCTUnwrap(fixture.requests.first { $0.url?.lastPathComponent == "updatePlaylist.view" })
        let query = try XCTUnwrap(URLComponents(url: try XCTUnwrap(write.url), resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(query.filter { $0.name == "songIndexToRemove" }.compactMap(\.value), ["3", "1"])
        _ = try await connector.removeFromServerPlaylist(id: "list.a-42", itemIDs: ["target"])
        XCTAssertEqual(fixture.requests.filter { $0.url?.lastPathComponent == "updatePlaylist.view" }.count, 1)
    }

    func testUnreadableRowsAndUnconfirmedWritesCannotChangeTheMirror() async throws {
        for mode in [PlaylistDescriptionHTTPFixture.Mode.badEntry, .mismatch] {
            let fixture = PlaylistDescriptionHTTPFixture(mode: mode)
            let (connector, session) = makeSource(fixture)
            defer { session.invalidateAndCancel() }
            do {
                _ = try await connector.removeFromServerPlaylist(id: "list.a-42", itemIDs: ["song.a-2"])
                XCTFail("Unexpected update")
            } catch {
                XCTAssertEqual(fixture.requests.filter { $0.url?.lastPathComponent == "updatePlaylist.view" }.count,
                               mode == .badEntry ? 0 : 1)
            }
        }
    }

    func testPermissionFallbackSurvivesRescanAndRestoresThroughAddToPlaylist() async throws {
        for mode in [PlaylistDescriptionHTTPFixture.Mode.rejected, .smart, .forbidden, .timeout, .unauthorized] {
            let fixture = PlaylistDescriptionHTTPFixture(mode: mode)
            let (connector, session) = makeSource(fixture)
            defer { session.invalidateAndCancel() }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let library = MusicLibrary(storageDirectory: root)
            let sources = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
            let source = MusicSource(id: await connector.sourceID, name: "Server", type: .navidrome,
                                     host: "primary.invalid", useSsl: true, connectionConfiguration: .init(
                                        localEndpoint: .init(host: "primary.invalid", port: 443, useSsl: true),
                                        publicEndpoint: .init(host: "secondary.invalid", port: 443, useSsl: true)))
            sources.add(source)
            let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
            let songs = ["song.a-1", "song.a-2"].map {
                Song(id: "local-" + $0, title: $0, duration: 60, fileFormat: .mp3,
                     filePath: "/songs/" + $0 + ".mp3", sourceID: source.id)
            }
            library.addSongs(songs)
            await library.waitForPendingIndex()
            let snapshot = try await connector.fetchServerPlaylists()
            let playlistID = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: "list.a-42")
            func sync(_ target: MusicLibrary) {
                _ = ServerPlaylistMirror.apply(snapshot: snapshot, source: source, library: target)
            }
            sync(library)
            let target = songs[0]
            if mode == .timeout || mode == .unauthorized {
                do {
                    _ = try await ServerPlaylistRemovalService.remove([target], from: playlistID, library: library,
                                                                      sourcesStore: sources, sourceManager: manager)
                    XCTFail("Unconfirmed removal")
                } catch {
                    XCTAssertEqual(library.songIDs(forPlaylist: playlistID), songs.map(\.id))
                    XCTAssertTrue(library.locallyRemovedMirrorSongs(in: playlistID).isEmpty)
                }
                continue
            }
            let localOnly = try await ServerPlaylistRemovalService.remove([target], from: playlistID, library: library,
                                                                          sourcesStore: sources, sourceManager: manager)
            XCTAssertTrue(localOnly)
            sync(library)
            XCTAssertEqual(library.songs(forPlaylist: playlistID).map(\.id), [songs[1].id])
            XCTAssertEqual(library.songCount(forPlaylist: playlistID), 1)
            XCTAssertNotNil(library.song(id: target.id))
            guard case .success = await library.persistNowAndWait() else { return XCTFail("Persist failed") }
            let reloaded = MusicLibrary(storageDirectory: root)
            sync(reloaded)
            XCTAssertFalse(reloaded.contains(songID: target.id, inPlaylist: playlistID))
            XCTAssertTrue(ServerPlaylistAppendService.targets(for: [target], library: reloaded, sourcesStore: sources)
                .contains(where: { $0.id == playlistID }))
            let before = fixture.requests.count
            _ = try await ServerPlaylistAppendService.append([target], toMirrorPlaylist: playlistID, library: reloaded,
                                                            sourcesStore: sources, sourceManager: manager)
            XCTAssertEqual(fixture.requests.count, before)
            XCTAssertEqual(reloaded.songIDs(forPlaylist: playlistID), songs.map(\.id))
        }
    }

    func testEmptyDetailCommentOverridesStaleListComment() async throws {
        let fixture = PlaylistDescriptionHTTPFixture(mode: .emptyDetail)
        let (source, session) = makeSource(fixture)
        defer { session.invalidateAndCancel() }
        let snapshot = try await source.fetchServerPlaylists()
        XCTAssertEqual(snapshot.playlists.first?.descriptionText, "")
    }

    func testMirrorRefreshClearAndReloadKeepDescriptionSeparateFromMembership() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = MusicLibrary(storageDirectory: root)
        let source = MusicSource(id: UUID().uuidString, name: "Server", type: .navidrome)
        let id = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: "list")
        func snapshot(_ text: String?) -> ServerPlaylistSnapshot {
            ServerPlaylistSnapshot(playlists: [ServerPlaylist(id: "list", name: "List", trackIDs: ["missing"],
                descriptionText: text)])
        }
        _ = ServerPlaylistMirror.apply(snapshot: snapshot("Remote"), source: source, library: library)
        XCTAssertEqual(library.playlist(id: id)?.descriptionText, "Remote")
        _ = ServerPlaylistMirror.apply(snapshot: snapshot(nil), source: source, library: library)
        XCTAssertEqual(library.playlist(id: id)?.descriptionText, "Remote", "Unsupported snapshots must not clear text")
        let cleared = try XCTUnwrap(snapshot("").playlists.first)
        ServerPlaylistMirror.ProgressiveApplier(source: source, library: library).apply(cleared)
        XCTAssertEqual(library.playlist(id: id)?.descriptionText, "")
        let staleRead = ServerPlaylistMirror.ProgressiveApplier(source: source, library: library)
        ServerPlaylistMirror.applyAppended(snapshot("Changed remotely").playlists[0], source: source, library: library)
        staleRead.apply(snapshot("Old snapshot").playlists[0])
        _ = ServerPlaylistMirror.apply(snapshot: snapshot("Old snapshot"), source: source, library: library,
                                       readRevision: staleRead.readRevision)
        XCTAssertEqual(library.playlist(id: id)?.descriptionText, "Changed remotely")
        let local = library.createPlaylist(name: "Local", descriptionText: "Created with description")
        XCTAssertTrue(library.updatePlaylistDescription(id: local.id, description: "Local edit"))
        XCTAssertFalse(library.updatePlaylistDescription(id: id, description: "Unconfirmed local edit"))
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Persist failed") }
        let reloaded = MusicLibrary(storageDirectory: root)
        XCTAssertEqual(reloaded.playlist(id: id)?.descriptionText, "Changed remotely")
        XCTAssertEqual(reloaded.playlist(id: local.id)?.descriptionText, "Local edit")
    }

    private func names(_ fixture: PlaylistDescriptionHTTPFixture) -> [String] {
        fixture.requests.compactMap { $0.url?.lastPathComponent }
    }

    func testReorderRewritesKnownServersWithOneCreatePlaylistCall() async throws {
        let fixture = PlaylistDescriptionHTTPFixture(rows: ["song.a-1", "song.a-2", "song.a-1"])
        let (connector, session) = makeSource(fixture)
        defer { session.invalidateAndCancel() }
        let current = try await connector.serverPlaylistForReordering(id: "list.a-42")
        let ordered = ["song.a-2", "song.a-1", "song.a-1"]
        let result = try await connector.reorderServerPlaylist(
            id: "list.a-42", expectedTrackIDs: current.trackIDs, orderedTrackIDs: ordered
        )
        guard case .updated(let playlist) = result else { return XCTFail("Expected confirmed update") }
        XCTAssertEqual(playlist.trackIDs, ordered)
        XCTAssertEqual(fixture.trackIDs, ordered)
        XCTAssertFalse(names(fixture).contains("updatePlaylist.view"))
        let index = try XCTUnwrap(names(fixture).firstIndex(of: "createPlaylist.view"))
        let write = fixture.requests[index]
        XCTAssertEqual(write.httpMethod ?? "GET", "GET")
        let form = fixture.forms[index]
        XCTAssertEqual(form.filter { $0.name == "playlistId" }.compactMap(\.value), ["list.a-42"])
        XCTAssertEqual(form.filter { $0.name == "songId" }.compactMap(\.value), ordered)
        XCTAssertNil(form.first { $0.name == "name" })
    }

    func testReorderPostsTheTrackListWhenTheServerAcceptsForms() async throws {
        let rows = (1...400).map { "song.long-\($0)" }
        let fixture = PlaylistDescriptionHTTPFixture(rows: rows, acceptsFormPost: true)
        let (connector, session) = makeSource(fixture)
        defer { session.invalidateAndCancel() }
        let ordered = Array(rows.reversed())
        let result = try await connector.reorderServerPlaylist(
            id: "list.a-42", expectedTrackIDs: rows, orderedTrackIDs: ordered
        )
        guard case .updated(let playlist) = result else { return XCTFail("Expected confirmed update") }
        XCTAssertEqual(playlist.trackIDs, ordered)
        let index = try XCTUnwrap(names(fixture).firstIndex(of: "createPlaylist.view"))
        let write = fixture.requests[index]
        XCTAssertEqual(write.httpMethod, "POST")
        let urlQuery = URLComponents(url: try XCTUnwrap(write.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertNil(urlQuery.first { $0.name == "songId" })
        XCTAssertEqual(fixture.forms[index].filter { $0.name == "songId" }.compactMap(\.value), ordered)
    }

    func testReorderMovesBatchesToTheEndOnUnknownOrLongGetOnlyServers() async throws {
        // 自报别的类型: 不信 createPlaylist 的替换语义。
        let fixture = PlaylistDescriptionHTTPFixture(rows: ["a", "b", "c", "d"], serverType: "other-server")
        let (connector, session) = makeSource(fixture, type: .subsonic)
        defer { session.invalidateAndCancel() }
        let result = try await connector.reorderServerPlaylist(
            id: "list.a-42", expectedTrackIDs: ["a", "b", "c", "d"], orderedTrackIDs: ["d", "a", "b", "c"]
        )
        guard case .updated(let playlist) = result else { return XCTFail("Expected confirmed update") }
        XCTAssertEqual(playlist.trackIDs, ["d", "a", "b", "c"])
        XCTAssertFalse(names(fixture).contains("createPlaylist.view"))
        let writes = fixture.forms.enumerated().filter { names(fixture)[$0.offset] == "updatePlaylist.view" }.map(\.element)
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(writes.first?.filter { $0.name == "songIndexToRemove" }.compactMap(\.value), ["2", "1", "0"])
        XCTAssertEqual(writes.first?.filter { $0.name == "songIdToAdd" }.compactMap(\.value), ["a", "b", "c"])

        // 认得出的服务器, 但整份放不进网址又不收表单: 也退回按批挪动。
        let rows = (1...400).map { "song.long-\($0)" }
        let long = PlaylistDescriptionHTTPFixture(rows: rows)
        let (longConnector, longSession) = makeSource(long)
        defer { longSession.invalidateAndCancel() }
        let ordered = [rows[399]] + rows.dropLast()
        let longResult = try await longConnector.reorderServerPlaylist(
            id: "list.a-42", expectedTrackIDs: rows, orderedTrackIDs: ordered
        )
        guard case .updated(let longPlaylist) = longResult else { return XCTFail("Expected confirmed update") }
        XCTAssertEqual(longPlaylist.trackIDs, ordered)
        XCTAssertFalse(names(long).contains("createPlaylist.view"))
        XCTAssertEqual(names(long).filter { $0 == "updatePlaylist.view" }.count, 8)
        for request in long.requests { XCTAssertLessThan(request.url?.absoluteString.utf8.count ?? 0, 6_000) }
    }

    func testReorderNeverWritesOverAChangedSmartOrDeniedPlaylist() async throws {
        let rows = ["song.a-1", "song.a-2"]
        let reversed = ["song.a-2", "song.a-1"]
        for mode in [PlaylistDescriptionHTTPFixture.Mode.success, .smart, .rejected, .forbidden, .mismatch, .timeout] {
            let fixture = PlaylistDescriptionHTTPFixture(mode: mode)
            let (connector, session) = makeSource(fixture)
            defer { session.invalidateAndCancel() }
            if mode == .success {
                // 别处刚加了一首: 排序依据的那份已经不是服务器上的了。
                fixture.replaceRows(rows + ["song.elsewhere"])
                let result = try await connector.reorderServerPlaylist(
                    id: "list.a-42", expectedTrackIDs: rows, orderedTrackIDs: reversed
                )
                guard case .changed(let latest) = result else { return XCTFail("Expected changed playlist") }
                XCTAssertEqual(latest.trackIDs, rows + ["song.elsewhere"])
                XCTAssertEqual(fixture.trackIDs, rows + ["song.elsewhere"])
                // 交上来的不是同一批曲目: 一个请求都不发。
                let before = fixture.requests.count
                do {
                    _ = try await connector.reorderServerPlaylist(
                        id: "list.a-42", expectedTrackIDs: rows, orderedTrackIDs: ["song.a-2", "song.a-2"]
                    )
                    XCTFail("Unexpected write")
                } catch {}
                XCTAssertEqual(fixture.requests.count, before)
                continue
            }
            do {
                let result = try await connector.reorderServerPlaylist(
                    id: "list.a-42", expectedTrackIDs: rows, orderedTrackIDs: reversed
                )
                guard case .readOnly = result else { return XCTFail("Expected read-only for \(mode)") }
                XCTAssertTrue([.smart, .rejected, .forbidden].contains(mode))
            } catch {
                XCTAssertTrue([.mismatch, .timeout].contains(mode), "\(mode): \(error)")
            }
            if mode == .smart { XCTAssertFalse(names(fixture).contains("createPlaylist.view")) }
            XCTAssertEqual(fixture.trackIDs, rows)
        }
    }

    func testReorderServiceShowsTheNewOrderAndRollsBackWhenTheServerFails() async throws {
        for mode in [PlaylistDescriptionHTTPFixture.Mode.success, .timeout, .rejected] {
            for changedElsewhere in mode == .success ? [false, true] : [false] {
                let fixture = PlaylistDescriptionHTTPFixture(mode: mode)
                let (connector, session) = makeSource(fixture)
                defer { session.invalidateAndCancel() }
                let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                let library = MusicLibrary(storageDirectory: root)
                let sources = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
                let source = MusicSource(id: await connector.sourceID, name: "Server", type: .navidrome,
                                         host: "primary.invalid", useSsl: true, connectionConfiguration: .init(
                                            localEndpoint: .init(host: "primary.invalid", port: 443, useSsl: true),
                                            publicEndpoint: .init(host: "secondary.invalid", port: 443, useSsl: true)))
                sources.add(source)
                let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
                let songs = ["song.a-1", "song.a-2"].map {
                    Song(id: "local-" + $0, title: $0, duration: 60, fileFormat: .mp3,
                         filePath: "/songs/" + $0 + ".mp3", sourceID: source.id)
                }
                library.addSongs(songs)
                await library.waitForPendingIndex()
                let snapshot = try await connector.fetchServerPlaylists()
                _ = ServerPlaylistMirror.apply(snapshot: snapshot, source: source, library: library)
                let playlistID = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: "list.a-42")
                XCTAssertEqual(library.songIDs(forPlaylist: playlistID), songs.map(\.id))
                XCTAssertNotNil(ServerPlaylistReorderService.source(for: playlistID, sourcesStore: sources))

                let request = try XCTUnwrap(ServerPlaylistReorderService.begin(
                    playlistID: playlistID, listedOrder: [songs[1].id, songs[0].id],
                    library: library, sourcesStore: sources
                ))
                // 写服务器之前就按新先后显示; 上一次没写完时不接下一次。
                XCTAssertEqual(library.songIDs(forPlaylist: playlistID), [songs[1].id, songs[0].id])
                XCTAssertNil(ServerPlaylistReorderService.begin(
                    playlistID: playlistID, listedOrder: [songs[0].id, songs[1].id],
                    library: library, sourcesStore: sources
                ))
                if changedElsewhere {
                    // 别处又加了一份重复项: 成员没变, 但不是排序时依据的那份。
                    fixture.replaceRows(["song.a-1", "song.a-2", "song.a-2"])
                }
                do {
                    try await ServerPlaylistReorderService.commit(request, library: library, sourceManager: manager)
                    XCTAssertTrue(mode == .success && !changedElsewhere)
                    XCTAssertEqual(fixture.trackIDs, ["song.a-2", "song.a-1"])
                    XCTAssertEqual(library.songIDs(forPlaylist: playlistID), [songs[1].id, songs[0].id])
                } catch {
                    XCTAssertFalse(names(fixture).contains("createPlaylist.view") && mode == .success)
                    if changedElsewhere {
                        XCTAssertEqual(error as? ServerPlaylistReorderError, .changedOnServer)
                        XCTAssertEqual(fixture.trackIDs, ["song.a-1", "song.a-2", "song.a-2"])
                    } else if mode == .rejected {
                        XCTAssertEqual(error as? ServerPlaylistReorderError, .readOnly)
                        XCTAssertNil(ServerPlaylistReorderService.source(for: playlistID, sourcesStore: sources))
                    }
                    XCTAssertEqual(library.songIDs(forPlaylist: playlistID), songs.map(\.id))
                }
                // 写完(不论成败)就能接下一次; 服务器拒绝过的歌单不再给入口。
                let next = ServerPlaylistReorderService.begin(
                    playlistID: playlistID, listedOrder: Array(library.songIDs(forPlaylist: playlistID).reversed()),
                    library: library, sourcesStore: sources
                )
                XCTAssertEqual(next == nil, mode == .rejected)
            }
        }
    }

    private func makeSource(_ fixture: PlaylistDescriptionHTTPFixture, type: MusicSourceType = .navidrome)
        -> (SubsonicSource, URLSession) {
        let host = UUID().uuidString.lowercased() + ".invalid"
        PlaylistDescriptionHTTPProtocol.register(fixture, host: host)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PlaylistDescriptionHTTPProtocol.self]
        let session = URLSession(configuration: config)
        return (SubsonicSource(sourceID: host, sourceType: type, host: host, port: nil, useSsl: true,
                               basePath: nil, username: "qa", password: "qa", session: session), session)
    }
}

private final class PlaylistDescriptionHTTPFixture: @unchecked Sendable {
    enum Mode { case success, rejected, mismatch, readOnly, smart, emptyDetail, duplicateRows, badEntry, forbidden, timeout, unauthorized }
    let mode: Mode
    /// ping 里自报的服务器类型; nil 时连 OpenSubsonic 也不报(老 Subsonic / Airsonic)。
    let serverType: String?
    /// `getOpenSubsonicExtensions` 里带不带 formPost。
    let acceptsFormPost: Bool
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private var recordedForms: [[URLQueryItem]] = []
    private var comment = "服务器简介"
    var requests: [URLRequest] { lock.withLock { recorded } }
    /// 每个请求的全部参数: 网址里的加上 POST 表单里的, 与 `requests` 一一对应。
    var forms: [[URLQueryItem]] { lock.withLock { recordedForms } }
    var trackIDs: [String] { lock.withLock { rows } }
    private var rows: [String]
    init(mode: Mode = .success, rows: [String]? = nil, serverType: String? = "navidrome", acceptsFormPost: Bool = false) {
        self.mode = mode
        self.serverType = serverType
        self.acceptsFormPost = acceptsFormPost
        self.rows = rows ?? (mode == .duplicateRows ? ["unmatched", "target", "other", "target"] : ["song.a-1", "song.a-2"])
    }
    /// 模拟别处(网页端、别的设备)改了服务器上的歌单。
    func replaceRows(_ rows: [String]) { lock.withLock { self.rows = rows } }
    static func formItems(_ request: URLRequest) -> [URLQueryItem] {
        var items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            body = data
        }
        if let body, let text = String(data: body, encoding: .utf8), !text.isEmpty {
            var parts = URLComponents()
            parts.percentEncodedQuery = text.replacingOccurrences(of: "+", with: "%20")
            items += parts.queryItems ?? []
        }
        return items
    }
    func query(_ request: URLRequest) -> [String: String] {
        var parts = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20")
        return Dictionary((parts.queryItems ?? [])
            .compactMap { item in item.value.map { (item.name, $0) } }, uniquingKeysWith: { _, rhs in rhs })
    }
    func response(_ request: URLRequest) -> Data {
        let form = Self.formItems(request)
        return lock.withLock {
            recorded.append(request)
            recordedForms.append(form)
            func values(_ name: String) -> [String] { form.filter { $0.name == name }.compactMap(\.value) }
            var body: [String: Any] = ["status": "ok", "version": "1.16.1"]
            if let serverType {
                body["type"] = serverType
                body["openSubsonic"] = true
            }
            var playlist: [String: Any] = ["id": "list.a-42", "name": "List", "comment": comment,
                "owner": mode == .readOnly ? "another-user" : "qa", "readonly": mode == .smart, "songCount": rows.count,
                "entry": rows.map { ["id": $0] }]
            if mode == .badEntry { playlist["entry"] = [[:], ["id": "song.a-2"]] }
            switch request.url!.lastPathComponent {
            case "ping.view": break
            case "getPlaylists.view": body["playlists"] = ["playlist": [playlist]]
            case "getPlaylist.view":
                if mode == .emptyDetail { playlist["comment"] = "" }
                body["playlist"] = playlist
            case "getStarred2.view": body["starred2"] = [:] as [String: String]
            case "getUser.view": body["user"] = ["adminRole": false]
            case "updatePlaylist.view":
                if mode == .rejected { body = ["status": "failed", "error": ["code": 50, "message": "Denied"]] }
                else if mode != .mismatch {
                    let indices = values("songIndexToRemove").compactMap(Int.init)
                    rows = rows.enumerated().compactMap { indices.contains($0.offset) ? nil : $0.element }
                        + values("songIdToAdd")
                    comment = query(request)["comment"] ?? comment
                }
            case "createPlaylist.view":
                if mode == .rejected { body = ["status": "failed", "error": ["code": 50, "message": "Denied"]] }
                else if values("playlistId") == ["list.a-42"], mode != .mismatch { rows = values("songId") }
            case "getOpenSubsonicExtensions.view":
                let extensions: [[String: Any]] = acceptsFormPost ? [["name": "formPost", "versions": [1]]] : []
                body["openSubsonicExtensions"] = extensions
            default: body = ["status": "failed", "error": ["code": 70, "message": "Unknown method"]]
            }
            return try! JSONSerialization.data(withJSONObject: ["subsonic-response": body])
        }
    }
}

private final class PlaylistDescriptionHTTPProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [String: PlaylistDescriptionHTTPFixture] = [:]
    static func register(_ fixture: PlaylistDescriptionHTTPFixture, host: String) { lock.withLock { fixtures[host] = fixture } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let fixture = Self.lock.withLock({ Self.fixtures[url.host ?? ""] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        let isWrite = ["updatePlaylist.view", "createPlaylist.view"].contains(url.lastPathComponent)
        if isWrite, fixture.mode == .timeout {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let status = isWrite && fixture.mode == .forbidden ? 403 : (isWrite && fixture.mode == .unauthorized ? 401 : 200)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: status == 200 ? fixture.response(request) : Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
