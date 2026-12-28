import Foundation
import Testing
@testable import PrimuseKit

@Suite("CloudDriveStreamURLCache & resolver link reuse")
struct CloudDriveStreamURLCacheTests {
    @Test("Cache bounds entries to capacity using LRU eviction and honors TTL expiry")
    func boundedLRUAndExpiry() throws {
        var cache = CloudDriveStreamURLCache(capacity: 2)
        let t0 = Date(timeIntervalSince1970: 1_000)
        let keyA = CloudDriveStreamURLCache.Key(sourceID: "s1", type: .oneDrive, fileID: "a")
        let keyB = CloudDriveStreamURLCache.Key(sourceID: "s1", type: .oneDrive, fileID: "b")
        let keyC = CloudDriveStreamURLCache.Key(sourceID: "s1", type: .oneDrive, fileID: "c")

        let urlA = try #require(URL(string: "https://cdn.example/a"))
        let urlB = try #require(URL(string: "https://cdn.example/b"))
        let urlC = try #require(URL(string: "https://cdn.example/c"))

        cache.store(urlA, for: keyA, ttl: 60, now: t0)
        cache.store(urlB, for: keyB, ttl: 60, now: t0)
        // Touch A so B becomes the least-recently-used entry.
        #expect(cache.url(for: keyA, now: t0.addingTimeInterval(10)) == urlA)

        cache.store(urlC, for: keyC, ttl: 60, now: t0.addingTimeInterval(15))
        #expect(cache.count == 2)
        #expect(cache.url(for: keyB, now: t0.addingTimeInterval(15)) == nil)
        #expect(cache.url(for: keyA, now: t0.addingTimeInterval(15)) == urlA)
        #expect(cache.url(for: keyC, now: t0.addingTimeInterval(15)) == urlC)

        // Past expiry: evicted on read.
        #expect(cache.url(for: keyA, now: t0.addingTimeInterval(61)) == nil)
        #expect(cache.count == 1)
    }

    @Test("Source-scoped invalidation isolates unrelated cloud accounts")
    func sourceScopedInvalidation() throws {
        var cache = CloudDriveStreamURLCache(capacity: 128)
        let t0 = Date(timeIntervalSince1970: 2_000)
        let key1 = CloudDriveStreamURLCache.Key(sourceID: "s1", type: .dropbox, fileID: "/track.flac")
        let key2 = CloudDriveStreamURLCache.Key(sourceID: "s2", type: .dropbox, fileID: "/track.flac")
        let url1 = try #require(URL(string: "https://cdn.example/1"))
        let url2 = try #require(URL(string: "https://cdn.example/2"))

        cache.store(url1, for: key1, ttl: 300, now: t0)
        cache.store(url2, for: key2, ttl: 300, now: t0)
        cache.invalidate(sourceID: "s1")
        #expect(cache.url(for: key1, now: t0) == nil)
        #expect(cache.url(for: key2, now: t0) == url2)
    }

    @Test("CloudDriveStreamResolver reuses minted URLs until TTL expiry or invalidation")
    func resolverReusesMintedDownloadURLs() async throws {
        let fixture = StreamURLCacheFixture()
        defer { fixture.remove() }

        let clock = MutableDateBox(Date(timeIntervalSince1970: 10_000))
        let resolver = CloudDriveStreamResolver(
            session: fixture.session,
            quotaRegistry: RequestQuotaRegistry(),
            downloadURLCacheCapacity: 128,
            now: { clock.value }
        )
        let source = MusicSource(id: "od-\(fixture.id)", name: "OneDrive", type: .oneDrive)
        let song = Song(
            id: "song-1", title: "Track", fileFormat: .wav,
            filePath: "item-123", sourceID: source.id, fileSize: 10_000_000
        )
        let cred = SourceCredential(token: "valid-token")

        let first = try await resolver.resolve(for: song, source: source, credential: cred)
        let second = try await resolver.resolve(for: song, source: source, credential: cred)
        let third = try await resolver.streamURL(for: song, source: source, credential: cred)

        #expect(first.url.absoluteString == "https://cdn.example/mint-1")
        #expect(second.url == first.url)
        #expect(third == first.url)
        #expect(fixture.requestCount == 1)

        // Advance past OneDrive's 50-minute TTL -> re-mints.
        clock.advance(by: 51 * 60)
        let refreshed = try await resolver.resolve(for: song, source: source, credential: cred)
        #expect(refreshed.url.absoluteString == "https://cdn.example/mint-2")
        #expect(fixture.requestCount == 2)

        // Explicit file invalidation forces re-mint even within TTL.
        await resolver.invalidateCachedURL(sourceID: source.id, fileID: song.filePath)
        let afterFileInvalidate = try await resolver.resolve(for: song, source: source, credential: cred)
        #expect(afterFileInvalidate.url.absoluteString == "https://cdn.example/mint-3")
        #expect(fixture.requestCount == 3)

        // Session invalidation also clears cached URLs.
        await resolver.invalidateSession(sourceID: source.id)
        let afterSessionInvalidate = try await resolver.resolve(for: song, source: source, credential: cred)
        #expect(afterSessionInvalidate.url.absoluteString == "https://cdn.example/mint-4")
        #expect(fixture.requestCount == 4)
    }

    @Test("StreamResolverRegistry invalidation forces a fresh mint on the next resolve")
    func streamResolverRegistryInvalidationForcesFreshMint() async throws {
        let fixture = StreamURLCacheFixture()
        defer { fixture.remove() }

        let clock = MutableDateBox(Date(timeIntervalSince1970: 20_000))
        let cloudResolver = CloudDriveStreamResolver(
            session: fixture.session,
            quotaRegistry: RequestQuotaRegistry(),
            downloadURLCacheCapacity: 128,
            now: { clock.value }
        )
        let registry = StreamResolverRegistry()
        await registry.register(cloudResolver, for: [.oneDrive])

        let source = MusicSource(id: "reg-od-\(fixture.id)", name: "OneDrive", type: .oneDrive)
        let song = Song(
            id: "song-reg", title: "Track", fileFormat: .flac,
            filePath: "item-999", sourceID: source.id, fileSize: 8_000_000
        )
        let cred = SourceCredential(token: "valid-token")

        let first = try await registry.resolve(for: song, source: source, credential: cred)
        let second = try await registry.resolve(for: song, source: source, credential: cred)
        #expect(first.url.absoluteString == "https://cdn.example/mint-1")
        #expect(second.url == first.url)
        #expect(fixture.requestCount == 1)

        await registry.invalidateCachedStreamURL(sourceID: source.id, fileID: song.filePath)
        let third = try await registry.resolve(for: song, source: source, credential: cred)
        #expect(third.url.absoluteString == "https://cdn.example/mint-2")
        #expect(fixture.requestCount == 2)

        await registry.invalidateCachedStreamURLs(sourceID: source.id)
        let fourth = try await registry.resolve(for: song, source: source, credential: cred)
        #expect(fourth.url.absoluteString == "https://cdn.example/mint-3")
        #expect(fixture.requestCount == 3)

        #expect(CloudDriveStreamURLCache.shouldInvalidateCachedURL(for: HTTPResponseFailure(statusCode: 401)))
        #expect(CloudDriveStreamURLCache.shouldInvalidateCachedURL(for: HTTPResponseFailure(statusCode: 403)))
        #expect(CloudDriveStreamURLCache.shouldInvalidateCachedURL(for: HTTPResponseFailure(statusCode: 410)))
        #expect(CloudDriveStreamURLCache.shouldInvalidateCachedURL(for: StreamResolveError.badServerResponse(403)))
        #expect(CloudDriveStreamURLCache.shouldInvalidateCachedURL(for: StreamResolveError.authFailed))
        #expect(!CloudDriveStreamURLCache.shouldInvalidateCachedURL(for: HTTPResponseFailure(statusCode: 503)))
        #expect(!CloudDriveStreamURLCache.shouldInvalidateCachedURL(for: HTTPResponseFailure(statusCode: 404)))
    }
}

private final class MutableDateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ date: Date) { current = date }
    var value: Date { lock.withLock { current } }
    func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

private final class StreamURLCacheFixture: @unchecked Sendable {
    let id = UUID().uuidString
    let session: URLSession
    private let lock = NSLock()
    private var count = 0

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StreamURLCacheProtocol.self]
        config.httpAdditionalHeaders = ["X-URL-Cache-Fixture": id]
        self.session = URLSession(configuration: config)
        StreamURLCacheProtocol.register(self)
    }

    var requestCount: Int { lock.withLock { count } }

    func nextResponse(for request: URLRequest) -> (Int, Data) {
        let index = lock.withLock {
            count += 1
            return count
        }
        let payload = #"{"@microsoft.graph.downloadUrl":"https://cdn.example/mint-\#(index)"}"#
        return (200, Data(payload.utf8))
    }

    func remove() {
        StreamURLCacheProtocol.unregister(id)
        session.invalidateAndCancel()
    }
}

private final class StreamURLCacheProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixtures: [String: StreamURLCacheFixture] = [:]

    static func register(_ fixture: StreamURLCacheFixture) { lock.withLock { fixtures[fixture.id] = fixture } }
    static func unregister(_ id: String) { lock.withLock { _ = fixtures.removeValue(forKey: id) } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: "X-URL-Cache-Fixture"),
              let fixture = Self.lock.withLock({ Self.fixtures[id] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let (status, body) = fixture.nextResponse(for: request)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
