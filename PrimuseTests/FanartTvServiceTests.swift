import XCTest
import PrimuseKit
@testable import Primuse

@MainActor
final class FanartTvServiceTests: XCTestCase {
    private let sampleMBID = "a74b1b7f-71a5-4011-9441-d0b5e4122711"
    private let validAPIKey = "1234567890abcdef1234567890abcdef"
    private let validClientKey = "fedcba0987654321fedcba0987654321"

    func testClientSendsHeadersParsesArtworkAndCachesNotFoundCooldown() async throws {
        let requests = LockedBox<[URLRequest]>([])
        let statusToReturn = LockedBox<Int>(200)
        let client = FanartTvClient { request in
            requests.withLock { $0.append(request) }
            let code = statusToReturn.withLock { $0 }
            let payload: Data
            if code == 200 {
                payload = Data("""
                {
                  "name": "Radiohead",
                  "mbid_id": "a74b1b7f-71a5-4011-9441-d0b5e4122711",
                  "artistthumb": [
                    {"id": "1", "url": "http://assets.fanart.tv/fanart/music/rh/artistthumb/thumb-hd.jpg", "likes": "12"}
                  ],
                  "hdmusiclogo": [
                    {"id": "2", "url": "https://assets.fanart.tv/fanart/music/rh/hdmusiclogo/logo-hd.png", "likes": "9", "lang": "en"}
                  ]
                }
                """.utf8)
            } else {
                payload = Data("{}".utf8)
            }
            return (payload, Self.response(url: request.url!, status: code))
        }

        let creds = FanartTvCredentials(apiKey: validAPIKey, clientKey: validClientKey)
        let artwork = try await client.fetchArtistArtwork(mbid: sampleMBID, credentials: creds, languageCode: "en")
        XCTAssertEqual(artwork?.thumbURL?.absoluteString, "https://assets.fanart.tv/fanart/music/rh/artistthumb/thumb-hd.jpg")
        XCTAssertEqual(artwork?.logoURL?.absoluteString, "https://assets.fanart.tv/fanart/music/rh/hdmusiclogo/logo-hd.png")

        let firstRequest = requests.withLock { $0.first }
        XCTAssertEqual(firstRequest?.value(forHTTPHeaderField: "api-key"), validAPIKey)
        XCTAssertEqual(firstRequest?.value(forHTTPHeaderField: "client-key"), validClientKey)

        // 404 caches negative cooldown so immediate repeat skips network unless bypassed.
        statusToReturn.withLock { $0 = 404 }
        let missingMBID = "b10bbbfc-cf9e-42e0-be17-e2c3e1d2600d"
        let miss1 = try await client.fetchArtistArtwork(mbid: missingMBID, credentials: creds)
        XCTAssertNil(miss1)
        let countAfterMiss1 = requests.withLock { $0.count }
        let miss2 = try await client.fetchArtistArtwork(mbid: missingMBID, credentials: creds)
        XCTAssertNil(miss2)
        XCTAssertEqual(requests.withLock { $0.count }, countAfterMiss1)

        // 401 surfaces .unauthorized when bypassing cooldown.
        statusToReturn.withLock { $0 = 401 }
        do {
            _ = try await client.fetchArtistArtwork(mbid: missingMBID, credentials: creds, bypassCooldown: true)
            XCTFail("Expected unauthorized error")
        } catch let error as FanartTvError {
            XCTAssertEqual(error, .unauthorized)
        }
    }

    func testSettingsStoreSavesMasksTogglesPreservesClientKeyAndTestsConnection() async {
        let suiteName = "primuse.test.fanart.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let memoryKeychain = LockedBox<[String: String]>([:])
        let storage = FanartTvSettingsStore.KeychainStorage(
            read: { key in memoryKeychain.withLock { $0[key] } },
            write: { value, key in memoryKeychain.withLock { $0[key] = value }; return true },
            delete: { key in memoryKeychain.withLock { $0.removeValue(forKey: key) }; return true }
        )

        let nextStatus = LockedBox<Int>(200)
        let mockClient = FanartTvClient { request in
            let code = nextStatus.withLock { $0 }
            let body = code == 200
                ? Data("""
                {"mbid_id":"\(FanartTvPolicy.connectionTestMBID)","artistthumb":[{"url":"https://assets.fanart.tv/fanart/music/beatles/thumb.jpg","likes":"5"}]}
                """.utf8)
                : Data("{}".utf8)
            return (body, Self.response(url: request.url!, status: code))
        }

        let store = FanartTvSettingsStore(storage: storage, defaults: defaults, client: mockClient)
        XCTAssertFalse(store.isConfigured)
        XCTAssertFalse(store.isActive)
        XCTAssertTrue(store.isEnabled)
        XCTAssertTrue(store.showsWordmarkLogo)

        // Invalid short key rejected.
        XCTAssertFalse(store.save(apiKey: "too-short", clientKey: ""))
        XCTAssertFalse(store.isConfigured)

        // Save API key + optional client key.
        XCTAssertTrue(store.save(apiKey: validAPIKey, clientKey: validClientKey))
        XCTAssertTrue(store.isConfigured)
        XCTAssertTrue(store.isActive)
        XCTAssertEqual(store.maskedAPIKey, "1234••••cdef")
        XCTAssertEqual(store.maskedClientKey, "fedc••••4321")

        // Rotating API key with empty client key preserves existing client key.
        let rotatedAPIKey = "aaaa1111bbbb2222cccc3333dddd4444"
        XCTAssertTrue(store.save(apiKey: rotatedAPIKey, clientKey: ""))
        XCTAssertEqual(store.currentCredentials()?.apiKey, rotatedAPIKey)
        XCTAssertEqual(store.currentCredentials()?.clientKey, validClientKey)

        // Connection test success and failure.
        let okOutcome = await store.testConnection()
        XCTAssertEqual(okOutcome, .success)

        nextStatus.withLock { $0 = 401 }
        let failOutcome = await store.testConnection()
        if case .failure(let message) = failOutcome {
            XCTAssertFalse(message.isEmpty)
        } else {
            XCTFail("Expected unauthorized failure outcome")
        }

        // Toggle switches update isActive and revision.
        let revBefore = store.revision
        store.setEnabled(false)
        XCTAssertFalse(store.isActive)
        XCTAssertGreaterThan(store.revision, revBefore)

        store.removeClientKey()
        XCTAssertNil(store.maskedClientKey)
        XCTAssertEqual(store.currentCredentials()?.apiKey, rotatedAPIKey)

        store.remove()
        XCTAssertFalse(store.isConfigured)
        XCTAssertNil(store.currentCredentials())
    }

    func testArtistMetadataStorePrefersFanartPortraitAndLogoAndFallsBackToWikimedia() async {
        let mbid = sampleMBID
        let mbClient = WikipediaInsightClient { request in
            let url = request.url!
            let host = url.host ?? ""
            let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if host == "musicbrainz.org", path == "ws/2/artist" {
                let data = Data("""
                {"artists":[{"id":"\(mbid)","name":"Radiohead","score":100}]}
                """.utf8)
                return (data, Self.response(url: url, status: 200))
            }
            if host == "musicbrainz.org", path == "ws/2/artist/\(mbid)" {
                let data = Data("""
                {
                  "id":"\(mbid)","name":"Radiohead","type":"Group","country":"GB",
                  "relations":[
                    {"type":"wikidata","url":{"resource":"https://www.wikidata.org/wiki/Q44190"}}
                  ]
                }
                """.utf8)
                return (data, Self.response(url: url, status: 200))
            }
            if host == "www.wikidata.org" {
                let data = Data("""
                {
                  "entities":{"Q44190":{
                    "claims":{"P18":[{"rank":"preferred","mainsnak":{"snaktype":"value","datavalue":{"value":"Radiohead_live.jpg"}}}]}
                  }}
                }
                """.utf8)
                return (data, Self.response(url: url, status: 200))
            }
            if host == "commons.wikimedia.org" {
                let data = Data("""
                {
                  "query":{"pages":{"1":{
                    "imageinfo":[{
                      "thumburl":"https://upload.wikimedia.org/wikipedia/commons/thumb/a/a1/Radiohead_live.jpg/800px-Radiohead_live.jpg",
                      "descriptionurl":"https://commons.wikimedia.org/wiki/File:Radiohead_live.jpg",
                      "extmetadata":{
                        "LicenseShortName":{"value":"CC BY-SA 4.0"},
                        "Artist":{"value":"Jane Photographer"}
                      }
                    }]
                  }}}
                }
                """.utf8)
                return (data, Self.response(url: url, status: 200))
            }
            return (Data("{}".utf8), Self.response(url: url, status: 404))
        }

        let fanartStatus = LockedBox<Int>(200)
        let fanartClient = FanartTvClient { request in
            let code = fanartStatus.withLock { $0 }
            let body = code == 200
                ? Data("""
                {
                  "mbid_id":"\(mbid)",
                  "artistthumb":[{"url":"https://assets.fanart.tv/fanart/music/rh/artistthumb/hd.jpg","likes":"15"}],
                  "hdmusiclogo":[{"url":"https://assets.fanart.tv/fanart/music/rh/hdmusiclogo/wordmark.png","likes":"10","lang":"en"}]
                }
                """.utf8)
                : Data("{}".utf8)
            return (body, Self.response(url: request.url!, status: code))
        }

        let wikimediaCount = LockedBox<Int>(0)
        let fanartPortraitCount = LockedBox<Int>(0)
        let fanartLogoCount = LockedBox<Int>(0)
        let creds = FanartTvCredentials(apiKey: validAPIKey)

        let store = ArtistMetadataStore(
            storageURL: nil,
            client: mbClient,
            portraitFetcher: { _, _, _ in
                wikimediaCount.withLock { $0 += 1 }
                return Data([0xFF, 0xD8, 0xFF])
            },
            fanartClient: fanartClient,
            fanartCredentialsProvider: { creds },
            fanartShowsLogoProvider: { true },
            fanartPortraitFetcher: { _, _, _ in
                fanartPortraitCount.withLock { $0 += 1 }
                return Data([0xFF, 0xD8, 0xFF])
            },
            fanartLogoFetcher: { _, _, _ in
                fanartLogoCount.withLock { $0 += 1 }
                return Data([0x89, 0x50, 0x4E, 0x47])
            }
        )

        await store.loadIfNeeded(
            artistID: "artist-rh",
            artistName: "Radiohead",
            albums: [.init(title: "OK Computer", year: 1997)],
            allowNetwork: true,
            fetchPortraitIfEligible: true
        )

        let record = store.record(forArtistName: "Radiohead")
        XCTAssertNotNil(record?.portrait)
        XCTAssertEqual(record?.fanart?.thumbURL?.absoluteString, "https://assets.fanart.tv/fanart/music/rh/artistthumb/hd.jpg")
        XCTAssertEqual(record?.fanart?.logoURL?.absoluteString, "https://assets.fanart.tv/fanart/music/rh/hdmusiclogo/wordmark.png")
        XCTAssertEqual(fanartPortraitCount.withLock { $0 }, 1)
        XCTAssertEqual(fanartLogoCount.withLock { $0 }, 1)
        XCTAssertEqual(wikimediaCount.withLock { $0 }, 0, "Should skip Wikimedia download when Fanart.tv portrait succeeded")

        // When Fanart.tv returns 404, store falls back cleanly to Wikimedia portrait.
        fanartStatus.withLock { $0 = 404 }
        let fallbackStore = ArtistMetadataStore(
            storageURL: nil,
            client: mbClient,
            portraitFetcher: { _, _, _ in
                wikimediaCount.withLock { $0 += 1 }
                return Data([0xFF, 0xD8, 0xFF])
            },
            fanartClient: fanartClient,
            fanartCredentialsProvider: { creds },
            fanartShowsLogoProvider: { true },
            fanartPortraitFetcher: { _, _, _ in
                fanartPortraitCount.withLock { $0 += 1 }
                return Data([0xFF, 0xD8, 0xFF])
            },
            fanartLogoFetcher: { _, _, _ in
                fanartLogoCount.withLock { $0 += 1 }
                return Data([0x89, 0x50, 0x4E, 0x47])
            }
        )

        await fallbackStore.loadIfNeeded(
            artistID: "artist-rh-2",
            artistName: "Radiohead",
            albums: [.init(title: "OK Computer", year: 1997)],
            allowNetwork: true,
            fetchPortraitIfEligible: true
        )
        XCTAssertEqual(wikimediaCount.withLock { $0 }, 1, "Should fall back to Wikimedia when Fanart.tv returns 404")

        // Manual artwork editor trigger bypasses cooldown and refreshes Fanart.tv portrait + logo.
        fanartStatus.withLock { $0 = 200 }
        let manualOK = await fallbackStore.fetchFanartPortrait(
            artistID: "artist-rh-2",
            artistName: "Radiohead",
            albums: [.init(title: "OK Computer", year: 1997)]
        )
        XCTAssertTrue(manualOK)
        XCTAssertEqual(fanartPortraitCount.withLock { $0 }, 2)
        XCTAssertEqual(fanartLogoCount.withLock { $0 }, 2)
    }

    private nonisolated static func response(url: URL, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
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
