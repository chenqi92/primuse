import CoreGraphics
import Foundation
import ImageIO
import PrimuseKit
import UniformTypeIdentifiers
import XCTest
@testable import Primuse

final class CloudCacheLinkBackfillTests: XCTestCase {
    // MARK: - Workstream 1: Cloud Drive Opaque Cover Cache & Cross-Track Sharing

    func testOpaqueCloudCoverIDsShareDiskCacheAcrossTracksAndSurviveRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CloudCoverCacheTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = MetadataAssetStore(storageDirectory: root)
        let sourceID = "gdrive-source-1"
        let folderCoverID = "1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms"
        let redJPEG = try makeSolidJPEG(r: 220, g: 30, b: 30)
        let blueJPEG = try makeSolidJPEG(r: 30, g: 60, b: 230)

        let stored = await store.cacheSourceCover(
            redJPEG,
            songID: "track-1",
            sourceID: sourceID,
            reference: folderCoverID,
            maximumPixels: 480
        )
        XCTAssertTrue(stored)

        // Simulate app relaunch with a fresh MetadataAssetStore pointing at the same directory.
        let reopened = MetadataAssetStore(storageDirectory: root)
        XCTAssertEqual(
            reopened.cachedSourceCover(sourceID: sourceID, reference: folderCoverID, maximumPixels: 480, checksAge: false),
            redJPEG
        )
        // Track 1 hits via its song receipt.
        XCTAssertEqual(
            reopened.displayCoverData(songID: "track-1", reference: folderCoverID, sourceID: sourceID),
            redJPEG
        )
        // Track 2 shares the same folder cover ID without ever having written its own song receipt.
        XCTAssertEqual(
            reopened.displayCoverData(songID: "track-2", reference: folderCoverID, sourceID: sourceID),
            redJPEG
        )
        XCTAssertNotNil(
            reopened.displayCoverIdentity(songID: "track-2", reference: folderCoverID, sourceID: sourceID)
        )

        // refreshFocusedArtwork works for opaque cloud IDs (previously skipped because cacheID was nil).
        let refreshed = await reopened.refreshFocusedArtwork(
            songID: "track-2",
            sourceID: sourceID,
            reference: folderCoverID
        ) { blueJPEG }
        XCTAssertTrue(refreshed)
        XCTAssertEqual(
            reopened.cachedSourceCover(sourceID: sourceID, reference: folderCoverID, maximumPixels: 1536, checksAge: false),
            blueJPEG
        )
        XCTAssertEqual(
            reopened.displayCoverData(songID: "track-2", reference: folderCoverID, sourceID: sourceID),
            blueJPEG
        )

        // Removing Track 1 while retaining Track 2 must preserve the shared folder cover file.
        let track1 = Song(
            id: "track-1", title: "One", fileFormat: .flac,
            filePath: "audio-1", sourceID: sourceID, coverArtFileName: folderCoverID
        )
        let track2 = Song(
            id: "track-2", title: "Two", fileFormat: .flac,
            filePath: "audio-2", sourceID: sourceID, coverArtFileName: folderCoverID
        )
        let catalog = try LibraryCatalog(path: root.appendingPathComponent("library.sqlite").path)
        try catalog.apply(upserts: [track2])
        await reopened.invalidateRemovedSongCaches(
            songs: [track1],
            songIDs: [track1.id],
            reader: LibraryCatalogReader(catalog: { catalog }),
            lastWrittenBefore: Date().addingTimeInterval(60)
        )
        XCTAssertEqual(
            reopened.cachedSourceCover(sourceID: sourceID, reference: folderCoverID, maximumPixels: 1536, checksAge: false),
            blueJPEG
        )
    }

    // MARK: - Workstream 2: Coalescing, Expired-Link Retry, Google/OneDrive/115, Cleanup

    func testCloudDriveHelperDownloadToCacheDeduplicatesConcurrentDownloads() async throws {
        let payload = Data("shared-cloud-download-bytes".utf8)
        let fixture = CloudHTTPFixture(responses: [], responder: { _, _ in
            Thread.sleep(forTimeInterval: 0.05)
            return .init(status: 200, body: payload)
        })
        let session = fixture.session()
        defer {
            session.invalidateAndCancel()
            fixture.remove()
        }

        let helper = CloudDriveHelper(sourceID: fixture.id, requests: CloudRequestScheduler(), session: session)
        let path = "dedup-track-\(UUID().uuidString).flac"
        defer { helper.invalidateCachedFile(path: path) }
        let request = URLRequest(url: fixture.url)

        let urls = try await withThrowingTaskGroup(of: URL.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    try await helper.downloadToCache(request: request, for: path, session: session)
                }
            }
            var out: [URL] = []
            for try await url in group { out.append(url) }
            return out
        }

        XCTAssertEqual(fixture.requests.count, 1, "Concurrent downloadToCache calls must share one download")
        XCTAssertEqual(Set(urls).count, 1)
        let downloaded = try Data(contentsOf: try XCTUnwrap(urls.first))
        XCTAssertEqual(downloaded, payload)
    }

    func testOneDriveLocalURLReusesDownloadURLCacheAndGatesTCPRangeToIOS() async throws {
        #if os(iOS)
        XCTAssertTrue(OneDriveSource.usesTCPRangeTransport)
        #else
        XCTAssertFalse(OneDriveSource.usesTCPRangeTransport)
        #endif

        let payload = Data("onedrive-audio-bytes".utf8)
        let fixture = CloudHTTPFixture(responses: [], responder: { request, _ in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/me/drive/items/item-42") {
                Thread.sleep(forTimeInterval: 0.04)
                return .init(
                    status: 200,
                    body: Data(#"{"id":"item-42","@microsoft.graph.downloadUrl":"https://cdn.invalid/item-42"}"#.utf8)
                )
            }
            if url == "https://cdn.invalid/item-42" {
                return .init(status: 200, body: payload)
            }
            return .init(status: 404)
        })
        let session = fixture.session()
        defer {
            session.invalidateAndCancel()
            fixture.remove()
        }

        let source = OneDriveSource(
            sourceID: fixture.id,
            session: session,
            rangeSession: session,
            downloadSession: session,
            tokenProvider: { "token" },
            requests: CloudRequestScheduler()
        )
        defer { Task { await source.invalidateMetadataWritebackCache(for: "item-42") } }

        // Concurrent getDownloadURL calls deduplicate into one Graph GET.
        let resolvedURLs = try await withThrowingTaskGroup(of: URL.self) { group in
            for _ in 0..<4 {
                group.addTask { try await source.getDownloadURL(for: "item-42") }
            }
            var results: [URL] = []
            for try await url in group { results.append(url) }
            return results
        }
        XCTAssertEqual(Set(resolvedURLs), [URL(string: "https://cdn.invalid/item-42")!])
        let metadataCallsBeforeLocalURL = fixture.requests.filter { $0.url?.path.contains("/me/drive/items/item-42") == true }.count
        XCTAssertEqual(metadataCallsBeforeLocalURL, 1)

        // localURL reuses cached downloadURL without issuing a second Graph GET.
        let local = try await source.localURL(for: "item-42")
        XCTAssertEqual(try Data(contentsOf: local), payload)
        let metadataCallsAfterLocalURL = fixture.requests.filter { $0.url?.path.contains("/me/drive/items/item-42") == true }.count
        XCTAssertEqual(metadataCallsAfterLocalURL, 1)
    }

    func testGoogleDriveLocalURLResolvesSidecarPathAndSetsAcknowledgeAbuse() async throws {
        let coverBytes = Data("sidecar-cover-bytes".utf8)
        let fixture = CloudHTTPFixture(responses: [], responder: { request, _ in
            let url = request.url?.absoluteString ?? ""
            if request.url?.path == "/drive/v3/files/audio123" {
                return .init(
                    status: 200,
                    body: Data(#"{"id":"audio123","name":"Song.flac","parents":["folder-9"]}"#.utf8)
                )
            }
            if request.url?.path == "/drive/v3/files" {
                return .init(
                    status: 200,
                    body: Data(#"{"files":[{"id":"cover999","name":"Song-cover.jpg","mimeType":"image/jpeg","size":"19","parents":["folder-9"]}]}"#.utf8)
                )
            }
            if request.url?.path == "/drive/v3/files/cover999",
               url.contains("alt=media"),
               url.contains("acknowledgeAbuse=true"),
               url.contains("supportsAllDrives=true") {
                return .init(status: 200, body: coverBytes)
            }
            return .init(status: 404, body: Data("unexpected \(url)".utf8))
        })
        let session = fixture.session()
        defer {
            session.invalidateAndCancel()
            fixture.remove()
        }

        let source = GoogleDriveSource(
            sourceID: fixture.id,
            session: session,
            downloadSession: session,
            tokenProvider: { "token" },
            requests: CloudRequestScheduler()
        )
        defer { Task { await source.invalidateMetadataWritebackCache(for: "audio123-cover.jpg") } }

        let fileURL = try await source.localURL(for: "audio123-cover.jpg")
        XCTAssertEqual(try Data(contentsOf: fileURL), coverBytes)
        XCTAssertTrue(
            fixture.requests.contains { req in
                req.url?.path == "/drive/v3/files/cover999"
                    && req.url?.query?.contains("acknowledgeAbuse=true") == true
            }
        )
    }

    func testExpiredDownloadLinkInvalidatesAndRetriesOnceAcrossCloudSources() async throws {
        let rangePayload = Data("fresh-range".utf8)
        let fullPayload = Data("fresh-full-file".utf8)

        // 1. AliyunDriveSource: fetchRange + localURL recover from 403 stale URL.
        do {
            let linkIssueCount = LockedCounter()
            let fixture = CloudHTTPFixture(responses: [], responder: { request, _ in
                let path = request.url?.path ?? ""
                if path == "/adrive/v1.0/openFile/getDownloadUrl" {
                    let n = linkIssueCount.increment()
                    let link = n == 1 ? "https://cdn.invalid/stale" : "https://cdn.invalid/fresh"
                    return .init(status: 200, body: Data("{\"url\":\"\(link)\"}".utf8))
                }
                if path == "/stale" { return .init(status: 403) }
                if path == "/fresh" {
                    if request.value(forHTTPHeaderField: "Range") != nil {
                        return .init(status: 206, body: rangePayload)
                    }
                    return .init(status: 200, body: fullPayload)
                }
                return .init(status: 404)
            })
            let session = fixture.session()
            defer { session.invalidateAndCancel(); fixture.remove() }
            let source = AliyunDriveSource(
                sourceID: fixture.id, session: session,
                rangeSession: session, downloadSession: session,
                tokenProvider: { "tok" }, initialDriveID: "drv-1", requests: CloudRequestScheduler()
            )
            let data = try await source.fetchRange(path: "f-1", offset: 0, length: Int64(rangePayload.count))
            XCTAssertEqual(data, rangePayload)
            XCTAssertEqual(linkIssueCount.value, 2)

            let local = try await source.localURL(for: "f-1")
            defer { try? FileManager.default.removeItem(at: local) }
            XCTAssertEqual(try Data(contentsOf: local), fullPayload)
            XCTAssertEqual(linkIssueCount.value, 2, "localURL reuses the refreshed link")
        }

        // 2. Pan123Source: fetchRange + localURL recover from 410 stale URL.
        do {
            let linkIssueCount = LockedCounter()
            let fixture = CloudHTTPFixture(responses: [], responder: { request, _ in
                let path = request.url?.path ?? ""
                if path == "/api/v1/file/download_info" {
                    let n = linkIssueCount.increment()
                    let link = n == 1 ? "https://cdn.invalid/stale-123" : "https://cdn.invalid/fresh-123"
                    return .init(status: 200, body: Data("{\"code\":0,\"data\":{\"downloadUrl\":\"\(link)\"}}".utf8))
                }
                if path == "/stale-123" { return .init(status: 410) }
                if path == "/fresh-123" {
                    return .init(status: request.value(forHTTPHeaderField: "Range") != nil ? 206 : 200,
                                 body: request.value(forHTTPHeaderField: "Range") != nil ? rangePayload : fullPayload)
                }
                return .init(status: 404)
            })
            let session = fixture.session()
            defer { session.invalidateAndCancel(); fixture.remove() }
            let source = Pan123Source(
                sourceID: fixture.id, session: session, rangeSession: session, downloadSession: session,
                tokenProvider: { "tok" }, requests: CloudRequestScheduler()
            )
            let local = try await source.localURL(for: "12345")
            defer { try? FileManager.default.removeItem(at: local) }
            XCTAssertEqual(try Data(contentsOf: local), fullPayload)
            XCTAssertEqual(linkIssueCount.value, 2)
        }

        // 3. GuangYaSource: localURL recovers from 401 stale URL.
        do {
            let linkIssueCount = LockedCounter()
            let fixture = CloudHTTPFixture(responses: [], responder: { request, _ in
                let path = request.url?.path ?? ""
                if path.hasSuffix(GuangYaAPIProtocol.downloadURLPath) {
                    let n = linkIssueCount.increment()
                    let link = n == 1 ? "https://cdn.invalid/stale-gy" : "https://cdn.invalid/fresh-gy"
                    return .init(
                        status: 200,
                        body: Data("{\"code\":0,\"msg\":\"ok\",\"data\":{\"signedURL\":\"\(link)\",\"urlDuration\":3600}}".utf8)
                    )
                }
                if path == "/stale-gy" { return .init(status: 401) }
                if path == "/fresh-gy" { return .init(status: 200, body: fullPayload) }
                return .init(status: 404)
            })
            let session = fixture.session()
            defer { session.invalidateAndCancel(); fixture.remove() }
            let config = GuangYaAPIProtocol.AppConfig(clientID: "cid", projectID: "pid", signSecret: "sec")
            let source = GuangYaSource(
                sourceID: fixture.id, session: session, rangeSession: session, downloadSession: session,
                tokenProvider: { "tok" }, configuration: config, requests: CloudRequestScheduler()
            )
            let local = try await source.localURL(for: "gy-1")
            defer { try? FileManager.default.removeItem(at: local) }
            XCTAssertEqual(try Data(contentsOf: local), fullPayload)
            XCTAssertEqual(linkIssueCount.value, 2)
        }

        // 4. PCloudSource: localURL recovers from 403 stale URL.
        do {
            let linkIssueCount = LockedCounter()
            let fixture = CloudHTTPFixture(responses: [], responder: { request, _ in
                let path = request.url?.path ?? ""
                if path == "/getfilelink" {
                    let n = linkIssueCount.increment()
                    let targetPath = n == 1 ? "/stale-pc" : "/fresh-pc"
                    return .init(
                        status: 200,
                        body: Data("{\"result\":0,\"hosts\":[\"cdn1.pcloud.com\"],\"path\":\"\(targetPath)\"}".utf8)
                    )
                }
                if path == "/stale-pc" { return .init(status: 403) }
                if path == "/fresh-pc" { return .init(status: 200, body: fullPayload) }
                return .init(status: 404)
            })
            let session = fixture.session()
            defer { session.invalidateAndCancel(); fixture.remove() }
            let source = PCloudSource(
                sourceID: fixture.id, session: session,
                tokenProvider: { .init(accessToken: "tok", extra: [PCloudAPIProtocol.apiHostKey: "api.pcloud.com"]) },
                requests: CloudRequestScheduler()
            )
            let local = try await source.localURL(for: "f900")
            defer { try? FileManager.default.removeItem(at: local) }
            XCTAssertEqual(try Data(contentsOf: local), fullPayload)
            XCTAssertEqual(linkIssueCount.value, 2)
        }
    }

    func testU115BoundedPickCodeCacheEvictsAndFallsBackToAPILookup() async throws {
        let fixture = CloudHTTPFixture(responses: [], responder: { request, _ in
            let path = request.url?.path ?? ""
            if path == "/open/ufile/files" {
                let items: [[String: Any]] = (1...4).map { idx in
                    ["fid": "\(100 + idx)", "pc": "pc\(idx)", "fn": "Track \(idx).flac", "fc": "1", "fs": 1024]
                }
                let body = try! JSONSerialization.data(withJSONObject: ["state": true, "data": items, "count": 4])
                return .init(status: 200, body: body)
            }
            if path == "/open/ufile/downurl" {
                let body = try! JSONSerialization.data(withJSONObject: [
                    "state": true,
                    "data": ["101": ["url": ["url": "https://cdn.invalid/track1.flac"]]],
                ])
                return .init(status: 200, body: body)
            }
            if path == "/open/folder/get_info" {
                let body = try! JSONSerialization.data(withJSONObject: [
                    "state": true,
                    "data": ["file_id": "101", "parent_id": "42"],
                ])
                return .init(status: 200, body: body)
            }
            return .init(status: 404)
        })
        let session = fixture.session()
        defer {
            session.invalidateAndCancel()
            fixture.remove()
            _ = CloudTokenManager.deleteStoredCredentials(for: fixture.id)
        }
        let tokens = CloudTokenManager(sourceID: fixture.id)
        _ = await tokens.saveTokens(.init(accessToken: "u115-tok", refreshToken: "u115-ref"))

        let source = U115Source(
            sourceID: fixture.id,
            session: session,
            rangeSession: session,
            requests: CloudRequestScheduler(),
            lookupCacheCapacity: 2
        )
        let listed = try await source.listFiles(at: "42")
        XCTAssertEqual(listed.count, 4)
        let fileIDCount = await source.cachedFileIDCountForTesting()
        let parentCount = await source.cachedParentCountForTesting()
        XCTAssertEqual(fileIDCount, 2, "fileIDByPickCode must stay bounded to configured capacity")
        XCTAssertEqual(parentCount, 2, "parentByPickCode must stay bounded to configured capacity")

        // pc1 was evicted from the 2-slot LRU cache; displayName must still resolve via downurl + get_info + listFiles.
        let name = try await source.displayName(for: "pc1")
        XCTAssertEqual(name, "Track 1.flac")
        XCTAssertTrue(fixture.requests.contains { $0.url?.path == "/open/ufile/downurl" })
        XCTAssertTrue(fixture.requests.contains { $0.url?.path == "/open/folder/get_info" })
    }

    func testSourceManagerRemovesAbandonedUnavailableNamespaces() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AbandonedNamespaceTests-\(UUID().uuidString)", isDirectory: true)
        let caches = root.appendingPathComponent("Caches", isDirectory: true)
        let temporary = root.appendingPathComponent("Tmp", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let currentNamespace = SourceFileCacheLayout.unavailableNamespacePrefix + UUID().uuidString
        let abandonedNamespace = SourceFileCacheLayout.unavailableNamespacePrefix + UUID().uuidString

        let sourceDir = caches
            .appendingPathComponent("primuse_cloud_cache", isDirectory: true)
            .appendingPathComponent("source-a", isDirectory: true)
        let oldDir = sourceDir.appendingPathComponent(abandonedNamespace, isDirectory: true)
        let liveDir = sourceDir.appendingPathComponent(currentNamespace, isDirectory: true)
        try FileManager.default.createDirectory(at: oldDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: liveDir, withIntermediateDirectories: true)

        let removed = SourceManager.removeAbandonedSourceCacheNamespaces(
            caches: caches,
            temporary: temporary,
            currentNamespace: currentNamespace
        )
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveDir.path))
    }

    // MARK: - Workstream 3: Backfill Rate Limit, TCP Pool, Prefetch, Cloud Lyrics Cache

    @MainActor
    func testMetadataBackfillRateLimitDecouplesTransient429FromSourceUnavailable() {
        let transientErrors: [Error] = [
            CloudDriveError.rateLimited,
            CloudDriveError.apiError(429, "Too Many Requests"),
            HTTPResponseFailure(statusCode: 429, retryAfter: nil, isRateLimited: true),
            HTTPResponseFailure(statusCode: 429, retryAfter: 15, isRateLimited: true),
            HTTPResponseFailure(statusCode: 503, retryAfter: 10),
            RemoteMediaHTTPError(service: "OpenList", statusCode: 429, retryAfter: 20),
        ]
        for error in transientErrors {
            XCTAssertFalse(MetadataBackfillService.isSourceUnavailableBackfillError(error), "\(error)")
            XCTAssertTrue(MetadataBackfillService.isTransientRateLimitBackfillError(error), "\(error)")
        }

        // Long lockouts (> 5 min) and auth failures (even with short Retry-After) still park the source.
        for error in [
            HTTPResponseFailure(statusCode: 429, retryAfter: 3600, isRateLimited: true),
            HTTPResponseFailure(statusCode: 401),
            HTTPResponseFailure(statusCode: 401, retryAfter: 10),
            RemoteMediaHTTPError(service: "OpenList", statusCode: 401, retryAfter: 10),
            CloudDriveError.tokenExpired,
            CloudDriveError.downloadQuotaExceeded(service: "123", detail: "quota"),
        ] as [Error] {
            XCTAssertTrue(MetadataBackfillService.isSourceUnavailableBackfillError(error), "\(error)")
            XCTAssertFalse(MetadataBackfillService.isTransientRateLimitBackfillError(error), "\(error)")
        }

        // Cooldown state escalates exponentially, clamps Retry-After, isolates sources, and resets on success.
        var state = MetadataBackfillRateLimitState()
        var now = Date(timeIntervalSince1970: 10_000)
        XCTAssertEqual(state.recordHit(sourceID: "src-a", suggestedRetryAfter: nil, now: now), .coolsDown(15))
        now += 5
        XCTAssertEqual(state.coolingDownSourceIDs(now: now), ["src-a"])
        XCTAssertFalse(state.isCoolingDown(sourceID: "src-b", now: now))
        // Requests that were already on their way count as the same hit; the longest wait wins.
        XCTAssertEqual(state.recordHit(sourceID: "src-a", suggestedRetryAfter: 40, now: now), .alreadyCooling)
        XCTAssertEqual(state.recordHit(sourceID: "src-a", suggestedRetryAfter: nil, now: now), .alreadyCooling)
        XCTAssertEqual(state.consecutiveHits(sourceID: "src-a"), 1)
        XCTAssertEqual(state.remainingCooldown(sourceID: "src-a", now: now), 40)
        now += 40
        XCTAssertEqual(state.coolingDownSourceIDs(now: now), [])
        XCTAssertEqual(state.recordHit(sourceID: "src-a", suggestedRetryAfter: nil, now: now), .coolsDown(30))
        now += 30
        XCTAssertEqual(state.recordHit(sourceID: "src-a", suggestedRetryAfter: 2, now: now), .coolsDown(5))
        // Still refused after the last allowed rest: no more waiting, and the count starts over.
        for _ in state.consecutiveHits(sourceID: "src-a")..<MetadataBackfillRateLimitState.maximumConsecutiveHits {
            now += 300
            XCTAssertEqual(state.recordHit(sourceID: "src-a", suggestedRetryAfter: 60, now: now), .coolsDown(60))
        }
        now += 300
        XCTAssertEqual(state.recordHit(sourceID: "src-a", suggestedRetryAfter: 60, now: now), .givesUp)
        XCTAssertEqual(state.consecutiveHits(sourceID: "src-a"), 0)
        XCTAssertEqual(state.recordHit(sourceID: "src-a", suggestedRetryAfter: nil, now: now), .coolsDown(15))
        state.recordSuccess(sourceID: "src-a")
        XCTAssertFalse(state.isCoolingDown(sourceID: "src-a", now: now))
        XCTAssertEqual(state.consecutiveHits(sourceID: "src-a"), 0)
    }

    func testTCPBoundedConnectionPoolAllowsConcurrentSlotsAndReusesWarmConnection() async throws {
        final class FakeConn: Sendable { let id: Int; init(_ id: Int) { self.id = id } }
        let pool = TCPBoundedConnectionPool<FakeConn>(maxConnections: 3)

        // Acquire all 3 slots concurrently without blocking.
        let c1 = try await pool.acquire { _ in true }
        let c2 = try await pool.acquire { _ in true }
        let c3 = try await pool.acquire { _ in true }
        XCTAssertNil(c1)
        XCTAssertNil(c2)
        XCTAssertNil(c3)
        let activeAtCap = await pool.currentActiveCount
        XCTAssertEqual(activeAtCap, 3)

        // 4th caller queues until a slot is released, then receives the warm connection.
        let fourth = Task { try await pool.acquire { _ in true } }
        try await Task.sleep(for: .milliseconds(25))
        let warm = FakeConn(77)
        await pool.release(warm) { _ in true }
        let handedOff = try await fourth.value
        XCTAssertEqual(handedOff?.id, 77)

        // 5th caller queued and cancelled does not leak slots.
        let cancelledWaiter = Task { try await pool.acquire { _ in true } }
        try await Task.sleep(for: .milliseconds(20))
        cancelledWaiter.cancel()
        do {
            _ = try await cancelledWaiter.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {}

        await pool.release(FakeConn(1)) { _ in true }
        await pool.release(FakeConn(2)) { _ in true }
        await pool.release(FakeConn(3)) { _ in true }
        let finalActive = await pool.currentActiveCount
        let finalIdle = await pool.currentIdleCount
        XCTAssertEqual(finalActive, 0)
        XCTAssertEqual(finalIdle, 3)
    }

    func testOneDrivePrefetchMetadataUsesGraphBatchAndWarmsDownloadURLCache() async throws {
        let fixture = CloudHTTPFixture(responses: [], responder: { request, _ in
            if request.url?.path == "/v1.0/$batch" {
                let body = Self.bodyData(of: request)
                let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                let subRequests = (json["requests"] as? [[String: Any]]) ?? []
                let subResponses: [[String: Any]] = subRequests.compactMap { sub in
                    guard let id = sub["id"] as? String,
                          let subURL = sub["url"] as? String else { return nil }
                    return [
                        "id": id,
                        "status": 200,
                        "body": ["@microsoft.graph.downloadUrl": "https://cdn.invalid/prefetched/\(id)?src=\(subURL.count)"],
                    ]
                }
                let data = try! JSONSerialization.data(withJSONObject: ["responses": subResponses])
                return .init(status: 200, body: data)
            }
            return .init(status: 404)
        })
        let session = fixture.session()
        defer { session.invalidateAndCancel(); fixture.remove() }

        let source = OneDriveSource(
            sourceID: fixture.id,
            session: session,
            tokenProvider: { "tok" },
            requests: CloudRequestScheduler()
        )
        let paths = (1...25).map { "item-\($0)" }
        await source.prefetchMetadata(paths: paths)

        // 25 items must split into 2 $batch calls (20 + 5).
        XCTAssertEqual(fixture.requests.count, 2)
        XCTAssertTrue(fixture.requests.allSatisfy { $0.url?.path == "/v1.0/$batch" })

        // Subsequent getDownloadURL calls must hit the warmed cache with 0 extra network calls.
        let url1 = try await source.getDownloadURL(for: "item-1")
        let url25 = try await source.getDownloadURL(for: "item-25")
        XCTAssertTrue(url1.absoluteString.hasPrefix("https://cdn.invalid/prefetched/"))
        XCTAssertTrue(url25.absoluteString.hasPrefix("https://cdn.invalid/prefetched/"))
        XCTAssertEqual(fixture.requests.count, 2)
    }

    func testDrimePrefetchMetadataListsEachUniqueParentOnceAndWarmsEntryCache() async throws {
        let fixture = CloudHTTPFixture(responses: [], responder: { request, _ in
            let query = request.url?.query ?? ""
            if query.contains("parentIds=500") {
                let body = Data(#"""
                {"data":[
                    {"id":101,"name":"01.flac","type":"audio","file_size":1024,"parent_id":500,"url":"api/v1/file-entries/101"},
                    {"id":102,"name":"02.flac","type":"audio","file_size":1024,"parent_id":500,"url":"api/v1/file-entries/102"}
                ],"current_page":1,"last_page":1}
                """#.utf8)
                return .init(status: 200, body: body)
            }
            if query.contains("parentIds=600") {
                let body = Data(#"""
                {"data":[
                    {"id":201,"name":"01.flac","type":"audio","file_size":2048,"parent_id":600,"url":"api/v1/file-entries/201"}
                ],"current_page":1,"last_page":1}
                """#.utf8)
                return .init(status: 200, body: body)
            }
            return .init(status: 404)
        })
        let session = fixture.session()
        defer { session.invalidateAndCancel(); fixture.remove() }

        let parentMap: [String: String] = [
            "101": "500",
            "102": "500",
            "201": "600",
        ]
        let source = DrimeSource(
            sourceID: fixture.id,
            session: session,
            parentLookup: { _, entryID in parentMap[entryID] },
            tokenProvider: { "drime-tok" }
        )

        await source.prefetchMetadata(paths: ["101", "102", "201"])
        XCTAssertEqual(fixture.requests.count, 2, "Each unique parent folder must be listed once")

        // Subsequent fileEntry lookups hit entriesByID without extra API calls.
        let e1 = try await source.fileEntry(for: "101", token: "drime-tok")
        let e2 = try await source.fileEntry(for: "102", token: "drime-tok")
        let e3 = try await source.fileEntry(for: "201", token: "drime-tok")
        XCTAssertEqual(e1.name, "01.flac")
        XCTAssertEqual(e2.name, "02.flac")
        XCTAssertEqual(e3.name, "01.flac")
        XCTAssertEqual(fixture.requests.count, 2)
    }

    func testGuangYaLyricsSidecarTargetAndCloudDirectoryCacheAvoidRepeatedAlbumListings() async throws {
        let fixture = CloudHTTPFixture(responses: [], responder: { request, _ in
            let path = request.url?.path ?? ""
            let query = request.url?.query ?? ""
            if path.hasSuffix(GuangYaAPIProtocol.fileDetailPath), query.contains("fileId=audio-1") {
                let body = Data(#"""
                {"code":0,"msg":"ok","data":{"fileInfo":{"fileId":"audio-1","fileName":"01 Dawn.flac","parentId":"album-folder","resType":1,"fileSize":4096}}}
                """#.utf8)
                return .init(status: 200, body: body)
            }
            if path.hasSuffix(GuangYaAPIProtocol.fileListPath) {
                XCTAssertTrue(query.contains("parentId=album-folder"), "Must list album folder, never root '/'")
                let body = Data(#"""
                {"code":0,"msg":"ok","data":{"total":4,"list":[
                    {"fileId":"audio-1","fileName":"01 Dawn.flac","parentId":"album-folder","resType":1,"fileSize":4096},
                    {"fileId":"lrc-1","fileName":"01 Dawn.lrc","parentId":"album-folder","resType":1,"fileSize":128},
                    {"fileId":"audio-2","fileName":"02 Noon.flac","parentId":"album-folder","resType":1,"fileSize":4096},
                    {"fileId":"lrc-2","fileName":"02 Noon.lrc","parentId":"album-folder","resType":1,"fileSize":256}
                ]}}
                """#.utf8)
                return .init(status: 200, body: body)
            }
            return .init(status: 404)
        })
        let session = fixture.session()
        defer { session.invalidateAndCancel(); fixture.remove() }

        let config = GuangYaAPIProtocol.AppConfig(clientID: "cid", projectID: "pid", signSecret: "sec")
        let source = GuangYaSource(
            sourceID: fixture.id,
            session: session,
            tokenProvider: { "gy-tok" },
            configuration: config,
            requests: CloudRequestScheduler()
        )
        let cache = LyricsSidecarDirectoryCache(ttl: 60)

        let song1 = Song(id: "s1", title: "Dawn", fileFormat: .flac, filePath: "audio-1", sourceID: fixture.id)
        let song2 = Song(id: "s2", title: "Noon", fileFormat: .flac, filePath: "audio-2", sourceID: fixture.id)

        let target1 = try await LyricsLoader.resolveCachedLyricsSidecarTarget(
            for: song1, connector: source, request: .current(pinned: nil), cache: cache
        )
        XCTAssertTrue(target1.exists)
        XCTAssertEqual(target1.existingPath, "lrc-1")
        XCTAssertEqual(target1.containerPath, "album-folder")
        XCTAssertEqual(fixture.requests.count, 2, "Track 1: 1 detail + 1 album folder list")

        // Track 2 in the same folder hits the sibling cache with 0 API calls.
        let target2 = try await LyricsLoader.resolveCachedLyricsSidecarTarget(
            for: song2, connector: source, request: .current(pinned: nil), cache: cache
        )
        XCTAssertTrue(target2.exists)
        XCTAssertEqual(target2.existingPath, "lrc-2")
        XCTAssertEqual(target2.containerPath, "album-folder")
        XCTAssertEqual(fixture.requests.count, 2, "Track 2 must reuse cached folder listing with 0 extra API calls")

        // Invalidation drops the cached folder so a fresh read re-queries the server.
        await cache.invalidate(sourceID: fixture.id, containerPath: "album-folder")
        _ = try await LyricsLoader.resolveCachedLyricsSidecarTarget(
            for: song1, connector: source, request: .current(pinned: nil), cache: cache
        )
        XCTAssertEqual(fixture.requests.count, 4)
    }

    /// 列文件夹的途中有人写了歌词:列回来的是写之前的样子,这一次照用,不留给后面的歌。太大的文件夹也不留。
    func testAFolderListedWhileLyricsWereWrittenIsNotKept() async throws {
        let cache = LyricsSidecarDirectoryCache(ttl: 60)
        let lyrics = RemoteFileItem(name: "01 Dawn.lrc", path: "lrc-1", isDirectory: false, size: 10, modifiedDate: nil)
        func list(_ folder: String, _ answer: @escaping @Sendable () async -> [RemoteFileItem]) async throws -> [String] {
            try await cache.cachedOrListFiles(sourceID: "cloud", containerPath: folder, list: answer).map(\.path)
        }
        let before = try await list("album") {
            await cache.invalidate(sourceID: "cloud", containerPath: "album")
            return []
        }
        XCTAssertEqual(before, [])
        let after = try await list("album") { [lyrics] }
        XCTAssertEqual(after, ["lrc-1"], "the folder is listed again")
        let kept = try await list("album") { [] }
        XCTAssertEqual(kept, ["lrc-1"])

        let crowd = Array(repeating: lyrics, count: LibraryScale.maxMaterializedRows)
        _ = try await list("everything") { crowd }
        let listedAgain = try await list("everything") { [] }
        XCTAssertEqual(listedAgain, [])
    }

    // MARK: - Helpers

    private static func bodyData(of request: URLRequest) -> Data {
        if let body = request.httpBody, !body.isEmpty { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    private func makeSolidJPEG(r: UInt8, g: UInt8, b: UInt8) throws -> Data {
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = r
            pixels[i + 1] = g
            pixels[i + 2] = b
            pixels[i + 3] = 255
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let image = try XCTUnwrap(CGImage(
            width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let output = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return output as Data
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    @discardableResult
    func increment() -> Int { lock.withLock { count += 1; return count } }
}
