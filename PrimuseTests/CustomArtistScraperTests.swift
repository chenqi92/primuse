import XCTest
import PrimuseKit
@testable import Primuse

@MainActor
final class CustomArtistScraperTests: XCTestCase {
    private let sampleMBID = "a74b1b7f-71a5-4011-9441-d0b5e4122711"

    func testConfigStoreValidatesArtistOnlyConfigStripsSecretsAndBlocksHostPlaceholder() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseCustomArtistConfig-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ScraperConfigStore(configDirectory: tempDir)
        let json = #"""
        {
          "id": "theaudiodb-custom",
          "name": "TheAudioDB Custom",
          "version": 1,
          "capabilities": ["artist"],
          "secrets": {
            "apiKey": "user-secret-key-123456"
          },
          "artist": {
            "url": "https://www.theaudiodb.com/api/v1/json/{{secret.apiKey}}/search.php",
            "method": "GET",
            "params": { "s": "{{artist}}" },
            "assetHosts": ["*.theaudiodb.com"],
            "rule": {
              "path": "artists",
              "array": true,
              "fields": {
                "name": { "path": "strArtist" },
                "mbid": { "path": "strMusicBrainzID" },
                "portraitUrl": { "paths": ["strArtistThumb", "strArtistWideThumb"] },
                "logoUrl": { "path": "strArtistLogo" },
                "biography": { "paths": ["strBiographyCN", "strBiographyEN"] }
              }
            }
          }
        }
        """#

        let summary = try store.previewImportFromJSON(json)
        XCTAssertEqual(summary.capabilities, ["artist"])
        XCTAssertTrue(summary.includesSecrets)
        XCTAssertTrue(summary.domains.contains("www.theaudiodb.com"))
        XCTAssertTrue(summary.domains.contains("*.theaudiodb.com"))

        let imported = try store.confirmImport(summary)
        XCTAssertEqual(imported.count, 1)
        XCTAssertEqual(imported.first?.supportsArtist, true)
        XCTAssertEqual(imported.first?.secrets?["apiKey"], "user-secret-key-123456")

        // Encoded public JSON must never contain secrets.
        let encoded = try JSONEncoder().encode(imported[0])
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("user-secret-key-123456"))

        // Host placeholder must be rejected by origin validation.
        let hostInjection = #"""
        {
          "id": "bad-host-artist",
          "name": "Bad Host",
          "version": 1,
          "capabilities": ["artist"],
          "artist": {
            "url": "https://{{artist}}.evil.example/api",
            "method": "GET",
            "rule": { "format": "json" }
          }
        }
        """#
        XCTAssertThrowsError(try store.previewImportFromJSON(hostInjection))
    }

    func testConfigurableScraperSubstitutesSecretsHeadersAndFailsClosedWhenMissing() async throws {
        let capturedRequests = ArtistTestBox<[URLRequest]>([])
        let session = Self.makeMockSession { request in
            capturedRequests.withLock { $0.append(request) }
            let body = Data(#"""
            {
              "mbid_id": "a74b1b7f-71a5-4011-9441-d0b5e4122711",
              "artistthumb": [
                {"url": "https://assets.fanart.tv/fanart/music/rh/artistthumb/hd.jpg", "likes": "20"}
              ],
              "hdmusiclogo": [
                {"url": "https://assets.fanart.tv/fanart/music/rh/hdmusiclogo/wordmark.png", "likes": "10", "lang": "en"}
              ]
            }
            """#.utf8)
            return (body, Self.response(url: request.url!, status: 200))
        }

        let endpoint = EndpointConfig(
            url: "https://webservice.fanart.tv/v3/music/{{mbid}}",
            method: "GET",
            headers: ["api-key": "{{secret.apiKey}}"],
            assetHosts: ["assets.fanart.tv"],
            rule: ScraperJSONRule(format: .fanartArtist)
        )

        // 1) Missing secret fails closed with zero network calls.
        let missingSecretConfig = ScraperConfig(
            id: "fanart-custom-no-secret",
            name: "Fanart Custom",
            version: 1,
            capabilities: ["artist"],
            artist: endpoint,
            secrets: nil
        )
        let scraperNoSecret = ConfigurableScraper(
            config: missingSecretConfig,
            session: session,
            requestPool: .init()
        )
        let skipped = try await scraperNoSecret.fetchArtist(name: "Radiohead", mbid: sampleMBID)
        XCTAssertNil(skipped)
        XCTAssertEqual(capturedRequests.withLock { $0.count }, 0)

        // 2) Missing MBID skips network call when endpoint requires {{mbid}}.
        let configured = ScraperConfig(
            id: "fanart-custom",
            name: "Fanart Custom",
            version: 1,
            capabilities: ["artist"],
            artist: endpoint,
            secrets: ["apiKey": "my-secret-fanart-key-12345"]
        )
        let scraper = ConfigurableScraper(
            config: configured,
            session: session,
            requestPool: .init()
        )
        let noMBID = try await scraper.fetchArtist(name: "Radiohead", mbid: nil)
        XCTAssertNil(noMBID)
        XCTAssertEqual(capturedRequests.withLock { $0.count }, 0)

        // 3) Valid MBID + secret sends substituted header and parses portrait & logo.
        let result = try await scraper.fetchArtist(name: "Radiohead", mbid: sampleMBID)
        XCTAssertEqual(result?.portraitURL?.absoluteString, "https://assets.fanart.tv/fanart/music/rh/artistthumb/hd.jpg")
        XCTAssertEqual(result?.logoURL?.absoluteString, "https://assets.fanart.tv/fanart/music/rh/hdmusiclogo/wordmark.png")
        let sent = capturedRequests.withLock { $0.first }
        XCTAssertEqual(sent?.value(forHTTPHeaderField: "api-key"), "my-secret-fanart-key-12345")
    }

    func testCoordinatorChainingAndArtistMetadataStoreFallbackWithoutMusicBrainz() async {
        let mbid = sampleMBID
        let session = Self.makeMockSession { request in
            let url = request.url!
            if url.host == "profile.custom.test" {
                let data = Data(#"""
                {
                  "artist": {
                    "name": "Indie Band",
                    "mbid": "a74b1b7f-71a5-4011-9441-d0b5e4122711",
                    "bio": "Independent shoegaze quartet.",
                    "origin": "Taipei",
                    "portrait": "https://cdn.custom.test/indie-portrait.jpg"
                  }
                }
                """#.utf8)
                return (data, Self.response(url: url, status: 200))
            }
            if url.host == "logo.custom.test" {
                let data = Data(#"""
                {
                  "logo": "https://logo.custom.test/indie-logo.png"
                }
                """#.utf8)
                return (data, Self.response(url: url, status: 200))
            }
            return (Data("{}".utf8), Self.response(url: url, status: 404))
        }

        let profileConfig = ScraperConfig(
            id: "custom-profile",
            name: "Custom Profile",
            version: 1,
            capabilities: ["artist"],
            artist: EndpointConfig(
                url: "https://profile.custom.test/artist",
                method: "GET",
                params: ["q": "{{artist}}"],
                assetHosts: ["cdn.custom.test"],
                rule: ScraperJSONRule(
                    path: "artist",
                    fields: [
                        "name": .init(path: "name"),
                        "mbid": .init(path: "mbid"),
                        "biography": .init(path: "bio"),
                        "origin": .init(path: "origin"),
                        "portraitUrl": .init(path: "portrait"),
                    ]
                )
            )
        )
        let logoConfig = ScraperConfig(
            id: "custom-logo",
            name: "Custom Logo",
            version: 1,
            capabilities: ["artist"],
            artist: EndpointConfig(
                url: "https://logo.custom.test/music/{{mbid}}",
                method: "GET",
                rule: ScraperJSONRule(
                    fields: ["logoUrl": .init(path: "logo")]
                )
            )
        )

        let source1 = ScraperSourceConfig(id: "src-1", type: .custom(profileConfig.id), isEnabled: true, priority: 0)
        let source2 = ScraperSourceConfig(id: "src-2", type: .custom(logoConfig.id), isEnabled: true, priority: 1)
        let configsByID = [profileConfig.id: profileConfig, logoConfig.id: logoConfig]

        let coordinator = CustomArtistScraperCoordinator(
            sourcesProvider: { [source1, source2] },
            configLookup: { configsByID[$0] },
            scraperBuilder: { _, config in
                ConfigurableScraper(config: config, session: session, requestPool: .init())
            }
        )

        // MusicBrainz returns 404 for this indie artist; custom scrapers still populate everything!
        let emptyMBClient = WikipediaInsightClient { request in
            (Data("{\"artists\":[]}".utf8), Self.response(url: request.url!, status: 200))
        }

        let customPortraitCalls = ArtistTestBox<Int>(0)
        let customLogoCalls = ArtistTestBox<Int>(0)
        let wikimediaCalls = ArtistTestBox<Int>(0)

        let store = ArtistMetadataStore(
            storageURL: nil,
            client: emptyMBClient,
            portraitFetcher: { _, _, _ in
                wikimediaCalls.withLock { $0 += 1 }
                return Data([0xFF, 0xD8, 0xFF])
            },
            fanartCredentialsProvider: { nil },
            customArtistCoordinator: coordinator,
            customPortraitFetcher: { url, _, _, _ in
                XCTAssertEqual(url.absoluteString, "https://cdn.custom.test/indie-portrait.jpg")
                customPortraitCalls.withLock { $0 += 1 }
                return Data([0xFF, 0xD8, 0xFF])
            },
            customLogoFetcher: { url, _, _, _ in
                XCTAssertEqual(url.absoluteString, "https://logo.custom.test/indie-logo.png")
                customLogoCalls.withLock { $0 += 1 }
                return Data([0x89, 0x50, 0x4E, 0x47])
            }
        )

        await store.loadIfNeeded(
            artistID: "artist-indie",
            artistName: "Indie Band",
            albums: [.init(title: "Debut", year: 2024)],
            allowNetwork: true,
            fetchPortraitIfEligible: true
        )

        let record = store.record(forArtistName: "Indie Band")
        XCTAssertEqual(record?.musicBrainzID, mbid)
        XCTAssertEqual(record?.origin, "Taipei")
        XCTAssertEqual(record?.customBiography, "Independent shoegaze quartet.")
        XCTAssertEqual(record?.customBiographySourceName, "Custom Profile")
        XCTAssertEqual(customPortraitCalls.withLock { $0 }, 1)
        XCTAssertEqual(customLogoCalls.withLock { $0 }, 1)
        XCTAssertEqual(wikimediaCalls.withLock { $0 }, 0)

        // Manual artwork editor trigger refreshes custom scraper portrait.
        let refreshed = await store.fetchCustomScraperPortrait(
            artistID: "artist-indie",
            artistName: "Indie Band",
            albums: [.init(title: "Debut", year: 2024)]
        )
        XCTAssertTrue(refreshed)
        XCTAssertEqual(customPortraitCalls.withLock { $0 }, 2)
    }

    private nonisolated static func response(url: URL, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    private static func makeMockSession(
        handler: @escaping @Sendable (URLRequest) throws -> (Data, URLResponse)
    ) -> URLSession {
        let token = UUID().uuidString
        ArtistScraperMockURLProtocol.register(token: token, handler: handler)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ArtistScraperMockURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Primuse-Test-Token": token]
        return URLSession(configuration: config)
    }
}

private final class ArtistScraperMockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: @Sendable (URLRequest) throws -> (Data, URLResponse)] = [:]

    static func register(
        token: String,
        handler: @escaping @Sendable (URLRequest) throws -> (Data, URLResponse)
    ) {
        lock.lock()
        handlers[token] = handler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: "X-Primuse-Test-Token") != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let token = request.value(forHTTPHeaderField: "X-Primuse-Test-Token") ?? ""
        Self.lock.lock()
        let handler = Self.handlers[token]
        Self.lock.unlock()
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (data, response) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class ArtistTestBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
