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

private final class ServerFavoriteRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var values: [String] { lock.withLock { storage } }

    func append(_ value: String) { lock.withLock { storage.append(value) } }
}

/// 只答 `ping` 和 `getStarred2`:四首加星的歌按加星时间从新到旧,其中一首没有时间。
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
