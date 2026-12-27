import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

private final class MockAppleCatalogURLProtocol: URLProtocol {
    struct HandlerBox: Sendable {
        var respond: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    }

    static let state = OSAllocatedUnfairLock<HandlerBox?>(initialState: nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let box = Self.state.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try box.respond(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class SongStreamingLinksResolverTests: XCTestCase {
    override func tearDown() {
        MockAppleCatalogURLProtocol.state.withLock { $0 = nil }
        super.tearDown()
    }

    @MainActor
    func testVisibilityExcludesNonMusicAndStreamDescriptors() {
        let regular = Song(
            id: "s1",
            title: " Ocean Drive ",
            artistName: "Duke Dumont",
            duration: 206,
            fileFormat: .flac,
            filePath: "/Music/01.flac",
            sourceID: "src"
        )
        XCTAssertTrue(SongStreamingShareVisibilityPolicy.isSupported(song: regular, isMusic: true))
        XCTAssertFalse(SongStreamingShareVisibilityPolicy.isSupported(song: regular, isMusic: false))

        let stream = Song(
            id: "s2",
            title: "Live Radio",
            artistName: nil,
            duration: 0,
            fileFormat: .mp3,
            filePath: "/Radio/live.strm",
            sourceID: "src"
        )
        XCTAssertFalse(SongStreamingShareVisibilityPolicy.isSupported(song: stream, isMusic: true))

        let blank = Song(
            id: "s3",
            title: "   ",
            artistName: "Artist",
            duration: 180,
            fileFormat: .mp3,
            filePath: "/Music/blank.mp3",
            sourceID: "src"
        )
        XCTAssertFalse(SongStreamingShareVisibilityPolicy.isSupported(song: blank, isMusic: true))
    }

    func testResolverCachesDirectAppleMusicMatchAndSkipsDuringQuotaCooldown() async {
        let requestCount = OSAllocatedUnfairLock(initialState: 0)
        MockAppleCatalogURLProtocol.state.withLock {
            $0 = .init { request in
                requestCount.withLock { $0 += 1 }
                let payload = """
                {
                  "resultCount": 1,
                  "results": [
                    {
                      "trackName": "Ocean Drive",
                      "artistName": "Duke Dumont",
                      "collectionName": "Blasé Boys Club",
                      "trackTimeMillis": 206000,
                      "trackViewUrl": "https://music.apple.com/us/album/ocean-drive/102?i=103&uo=4"
                    }
                  ]
                }
                """
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, Data(payload.utf8))
            }
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockAppleCatalogURLProtocol.self]
        let session = URLSession(configuration: config)
        let registry = RequestQuotaRegistry()
        let resolver = SongStreamingLinkResolver(session: session, quotaRegistry: registry, cacheCapacity: 8)

        let first = await resolver.resolveAppleMusicMatch(
            title: "Ocean Drive",
            artist: "Duke Dumont",
            album: nil,
            duration: 206,
            preferredRegion: "US"
        )
        XCTAssertEqual(first?.url.absoluteString, "https://music.apple.com/us/album/ocean-drive/102?i=103")
        XCTAssertEqual(requestCount.withLock { $0 }, 1)

        let second = await resolver.resolveAppleMusicMatch(
            title: "Ocean Drive",
            artist: "Duke Dumont",
            album: nil,
            duration: 206,
            preferredRegion: "US"
        )
        XCTAssertEqual(second, first)
        XCTAssertEqual(requestCount.withLock { $0 }, 1)

        MockAppleCatalogURLProtocol.state.withLock {
            $0 = .init { request in
                requestCount.withLock { $0 += 1 }
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 429,
                    httpVersion: nil,
                    headerFields: ["Retry-After": "60"]
                )!
                return (response, Data())
            }
        }

        let rateLimited = await resolver.resolveAppleMusicMatch(
            title: "Another Track",
            artist: "Duke Dumont",
            album: nil,
            duration: 200,
            preferredRegion: "US"
        )
        XCTAssertNil(rateLimited)
        XCTAssertEqual(requestCount.withLock { $0 }, 2)

        let skippedWhileCooling = await resolver.resolveAppleMusicMatch(
            title: "Third Track",
            artist: "Duke Dumont",
            album: nil,
            duration: 210,
            preferredRegion: "US"
        )
        XCTAssertNil(skippedWhileCooling)
        XCTAssertEqual(requestCount.withLock { $0 }, 2)
    }
}
