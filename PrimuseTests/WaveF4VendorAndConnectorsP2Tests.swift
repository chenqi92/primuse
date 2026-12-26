import Foundation
import PrimuseKit
import Security
import XCTest
@testable import Primuse

/// Wave F4 Vendor AV3A & Connectors P2 regression tests (`PV-28` through `PV-33`).
final class WaveF4VendorAndConnectorsP2Tests: XCTestCase {

    // MARK: - PV-28 AV3A binaural division-by-zero guard & AASF bitrate validation

    func testAV3ARenderRejectsNonPositiveSampleRateInBinauralMode() {
        var renderer = AV3ARenderer()
        var pcm: [Float] = [0.25, -0.25, 0.5, -0.5, 0.1, -0.1, 0.2, -0.2]
        var outL = [Float](repeating: 0, count: 4)
        var outR = [Float](repeating: 0, count: 4)

        let rejectedZero: Bool = pcm.withUnsafeBufferPointer { pcmPtr in
            outL.withUnsafeMutableBufferPointer { lPtr in
                outR.withUnsafeMutableBufferPointer { rPtr in
                    var frame = VEAV3ADecodedFrame()
                    frame.pcm_interleaved = pcmPtr.baseAddress
                    frame.frame_count = 4
                    frame.channel_count = 2
                    frame.bed_channels = 2
                    frame.object_count = 0
                    frame.channel_number_index = 1
                    frame.sample_rate = 0
                    var outputs: [UnsafeMutablePointer<Float>?] = [lPtr.baseAddress, rPtr.baseAddress]
                    return outputs.withUnsafeMutableBufferPointer { outPtr in
                        AV3ARender(&renderer, &frame, 2, true, outPtr.baseAddress)
                    }
                }
            }
        }
        XCTAssertFalse(rejectedZero, "AV3ARender must reject sample_rate == 0 before binaural division")
        XCTAssertTrue(outL.allSatisfy(\.isFinite))
        XCTAssertTrue(outR.allSatisfy(\.isFinite))

        let acceptedValid: Bool = pcm.withUnsafeBufferPointer { pcmPtr in
            outL.withUnsafeMutableBufferPointer { lPtr in
                outR.withUnsafeMutableBufferPointer { rPtr in
                    var frame = VEAV3ADecodedFrame()
                    frame.pcm_interleaved = pcmPtr.baseAddress
                    frame.frame_count = 4
                    frame.channel_count = 2
                    frame.bed_channels = 2
                    frame.object_count = 0
                    frame.channel_number_index = 1
                    frame.sample_rate = 48_000
                    var outputs: [UnsafeMutablePointer<Float>?] = [lPtr.baseAddress, rPtr.baseAddress]
                    return outputs.withUnsafeMutableBufferPointer { outPtr in
                        AV3ARender(&renderer, &frame, 2, true, outPtr.baseAddress)
                    }
                }
            }
        }
        XCTAssertTrue(acceptedValid)
        XCTAssertTrue(outL.allSatisfy(\.isFinite))
        XCTAssertTrue(outR.allSatisfy(\.isFinite))
    }

    func testAV3AProbeAASFRejectsInvalidBitrateIndexInBedAndObjectsProfile() {
        func makeAASFHeader(bedBRIdx: UInt32, objBRIdx: UInt32) -> [UInt8] {
            var bits: [UInt8] = []
            func push(_ value: UInt32, width: Int) {
                for shift in stride(from: width - 1, through: 0, by: -1) {
                    bits.append(UInt8((value >> shift) & 1))
                }
            }
            push(0x41415346, width: 32) // "AASF"
            push(20, width: 24)         // hdr_size
            push(0, width: 32)          // raw_stream_length
            push(2, width: 4)           // audio_codec_id = 2
            push(1, width: 2)           // res = 16-bit
            push(0, width: 3)           // nn_type
            push(1, width: 3)           // coding_profile = 1 (bed + objects)
            push(0, width: 1)           // anc_data_index
            push(1, width: 2)           // sound_bed_type = 1
            push(2, width: 7)           // channel_number_index = 2 (5.1)
            push(bedBRIdx, width: 4)
            push(0, width: 7)           // object_count - 1 = 0 -> 1 object
            push(objBRIdx, width: 4)
            push(2, width: 4)           // sample_rate_idx = 2 (48kHz)
            while bits.count % 8 != 0 { bits.append(0) }
            var bytes: [UInt8] = []
            for i in stride(from: 0, to: bits.count, by: 8) {
                var b: UInt8 = 0
                for j in 0..<8 { b = (b << 1) | bits[i + j] }
                bytes.append(b)
            }
            while bytes.count < 24 { bytes.append(0) }
            return bytes
        }

        func probe(_ bytes: [UInt8]) -> Bool {
            var info = VEAV3AFrameInfo()
            return bytes.withUnsafeBufferPointer { ptr in
                ve_av3a_probe_aasf(ptr.baseAddress, ptr.count, &info)
            }
        }

        // Mixed invalid bed + valid object (total_bitrate_bps > 0 without PV-28 guard) MUST fail.
        XCTAssertFalse(probe(makeAASFHeader(bedBRIdx: 15, objBRIdx: 1)))
        // Mixed valid bed + invalid object (total_bitrate_bps > 0 without PV-28 guard) MUST fail.
        XCTAssertFalse(probe(makeAASFHeader(bedBRIdx: 0, objBRIdx: 15)))
        // Both valid indices MUST pass (positive control).
        XCTAssertTrue(probe(makeAASFHeader(bedBRIdx: 0, objBRIdx: 1)))
    }

    // MARK: - PV-29 OAuth cancellation box, OpenList non-media guard, OpenListSessionStore concurrency

    func testWebAuthenticationCancellationBoxCancelsInstalledSessionAndHandlesEarlyCancel() async {
        // 1. Cancel after install cancels the session and resumes with CancellationError.
        let box = WebAuthenticationCancellationBox()
        let sessionCancelled = LockedFlag()
        let task = Task<URL, Error> {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let reply = WebAuthenticationReply(continuation)
                    let ok = box.install(reply: reply) {
                        sessionCancelled.set(true)
                    }
                    if !ok { reply.finish(.failure(CancellationError())) }
                }
            } onCancel: {
                box.cancel()
            }
        }
        try? await Task.sleep(for: .milliseconds(30))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            XCTAssertTrue(sessionCancelled.get())
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // 2. Early cancel before install prevents session start.
        let earlyBox = WebAuthenticationCancellationBox()
        earlyBox.cancel()
        let startedAfterCancel = await withCheckedContinuation { outer in
            Task {
                _ = try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                    let reply = WebAuthenticationReply(continuation)
                    let started = earlyBox.install(reply: reply) {
                        XCTFail("cancelSession should not run if never started")
                    }
                    outer.resume(returning: started)
                    reply.finish(.failure(CancellationError()))
                }
            }
        }
        XCTAssertFalse(startedAfterCancel)
    }

    #if os(macOS)
    @MainActor
    func testMacOAuthBridgeStaleCancelDoesNotCancelSubsequentSession() {
        let bridge = MacOAuthBridge.shared
        defer { bridge.cancel() }

        let firstResult = LockedArray<String>()
        let secondResult = LockedArray<String>()
        let token1 = bridge.expectCallback(scheme: "primuse", registeredRedirectURI: "primuse://oauth/callback") { res in
            if case .failure = res { firstResult.append("failed") }
        }
        let token2 = bridge.expectCallback(scheme: "primuse", registeredRedirectURI: "primuse://oauth/callback") { res in
            if case .success(let url) = res { secondResult.append(url.absoluteString) }
            if case .failure = res { secondResult.append("failed") }
        }
        XCTAssertNotEqual(token1, token2)
        XCTAssertEqual(firstResult.snapshot, ["failed"])

        // Stale cancellation from session 1 must NOT cancel session 2.
        bridge.cancel(id: token1, reason: .failure(CancellationError()))
        XCTAssertTrue(secondResult.snapshot.isEmpty)

        let callbackURL = URL(string: "primuse://oauth/callback?code=ok&state=xyz")!
        XCTAssertTrue(bridge.handle(callbackURL))
        XCTAssertEqual(secondResult.snapshot, [callbackURL.absoluteString])
    }
    #endif

    func testOpenListLocalURLRejectsHTTP200HTMLErrorWithoutCachingFile() async throws {
        let host = "openlist-nonmedia-\(UUID().uuidString.lowercased()).invalid"
        let sourceID = "ol-\(UUID().uuidString)"
        defer { WaveF4MockHTTPProtocol.remove(host: host) }

        WaveF4MockHTTPProtocol.install(host: host) { request in
            let url = request.url!
            let path = url.path
            if path.hasSuffix("/api/me") {
                let json = #"{"code":200,"message":"success","data":{"username":"guest","base_path":"/","role":1}}"#
                return (200, ["Content-Type": "application/json"], Data(json.utf8))
            }
            if path.hasSuffix("/api/fs/get") {
                let json = #"{"code":200,"message":"success","data":{"name":"track.flac","size":1024,"is_dir":false,"raw_url":"https://\#(host)/d/track.flac"}}"#
                return (200, ["Content-Type": "application/json"], Data(json.utf8))
            }
            // Media download returns HTTP 200 with HTML error page!
            return (200, ["Content-Type": "text/html; charset=utf-8"], Data("<html><body>403 Forbidden</body></html>".utf8))
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaveF4MockHTTPProtocol.self]
        let source = OpenListSource(
            sourceID: sourceID, host: host, port: nil, useSsl: true, basePath: nil,
            username: "", password: "", sessionConfiguration: config
        )
        let helper = CloudDriveHelper(sourceID: sourceID)
        defer { helper.invalidateCachedFile(path: "/track.flac") }

        do {
            _ = try await source.localURL(for: "/track.flac")
            XCTFail("OpenList localURL must reject HTTP 200 HTML error page")
        } catch {
            XCTAssertFalse(helper.hasCached(path: "/track.flac"), "Non-media error response must never be cached")
        }
    }

    func testOpenListSessionStoreConcurrentFolderPasswordSavesDoNotClobberEachOther() async {
        let sourceID = "ol-race-\(UUID().uuidString)"
        defer { _ = OpenListSessionStore.deleteAll(sourceID: sourceID) }

        // Save 10 distinct folder passwords concurrently.
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<10 {
                group.addTask {
                    _ = OpenListSessionStore.saveFolderPassword("pass-\(i)", for: "/Folder\(i)", sourceID: sourceID)
                }
            }
        }
        // Only assert if Keychain writes are permitted in the test environment.
        if OpenListSessionStore.folderPassword(exactly: "/Folder0", sourceID: sourceID) != nil {
            for i in 0..<10 {
                XCTAssertEqual(
                    OpenListSessionStore.folderPassword(exactly: "/Folder\(i)", sourceID: sourceID),
                    "pass-\(i)",
                    "Folder \(i) password was lost in concurrent save"
                )
            }
        }
    }

    // MARK: - PV-30 Cancellable streamLocalFileChunks, SubsonicSource.disconnect reset, UPnP page cap

    func testStreamLocalFileChunksStopsReadingWhenConsumerCancelsEarly() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("chunk-stream-\(UUID().uuidString).bin")
        try Data(repeating: 0xAB, count: 512 * 1024).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let stream = streamLocalFileChunks(at: fileURL, chunkSize: 16 * 1024)
        var chunks = 0
        for try await chunk in stream {
            XCTAssertEqual(chunk.count, 16 * 1024)
            chunks += 1
            if chunks == 2 { break }
        }
        XCTAssertEqual(chunks, 2)
    }

    func testSubsonicDisconnectClearsAdminSessionAndCachedState() async throws {
        let host = "sub-disc-\(UUID().uuidString.lowercased()).invalid"
        defer { WaveF4MockHTTPProtocol.remove(host: host) }
        let loginCount = LockedCounter()
        let pingBody = #"{"subsonic-response":{"status":"ok","version":"1.16.1","type":"navidrome","openSubsonic":true}}"#
        let loginBody = #"{"token":"jwt-disc","id":"u1","username":"qa","isAdmin":true}"#

        WaveF4MockHTTPProtocol.install(host: host) { request in
            let path = request.url?.path ?? ""
            if path.contains("ping") {
                return (200, ["Content-Type": "application/json"], Data(pingBody.utf8))
            }
            if path.hasSuffix("/auth/login") {
                loginCount.increment()
                return (200, ["Content-Type": "application/json"], Data(loginBody.utf8))
            }
            return (200, ["Content-Type": "application/json"], Data("[]".utf8))
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaveF4MockHTTPProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let source = SubsonicSource(
            sourceID: "sub-\(UUID().uuidString)", sourceType: .navidrome, host: host, port: nil,
            useSsl: true, basePath: nil, username: "qa", password: "qa", session: session
        )
        _ = try await source.serverAdminAccess()
        XCTAssertEqual(loginCount.value, 1)

        await source.disconnect()
        let remaining = await source.navidromeAdminSession
        XCTAssertNil(remaining)

        _ = try await source.serverAdminAccess()
        XCTAssertEqual(loginCount.value, 2, "disconnect() must clear navidromeAdminSession so next admin call re-authenticates")
    }

    func testUPnPAllowsServerReturningMoreItemsThanRequestedPageSize() async throws {
        let host = "upnp-oversize-\(UUID().uuidString.lowercased()).invalid"
        defer { WaveF4MockHTTPProtocol.remove(host: host) }

        // Server returns 250 items even though UPnP requested 200 (compliant DLNA server ignoring RequestedCount).
        let itemsXML = (0..<250).map { i in
            """
            &lt;item id="item-\(i)" parentID="0" restricted="1"&gt;
              &lt;dc:title&gt;Track \(i)&lt;/dc:title&gt;
              &lt;upnp:class&gt;object.item.audioItem.musicTrack&lt;/upnp:class&gt;
              &lt;res protocolInfo="http-get:*:audio/flac:*" size="1024"&gt;https://\(host)/track-\(i).flac&lt;/res&gt;
            &lt;/item&gt;
            """
        }.joined()
        let didl = "&lt;DIDL-Lite xmlns=&quot;urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/&quot; xmlns:dc=&quot;http://purl.org/dc/elements/1.1/&quot; xmlns:upnp=&quot;urn:schemas-upnp-org:metadata-1-0/upnp/&quot;&gt;\(itemsXML)&lt;/DIDL-Lite&gt;"
        let soap = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
          <s:Body>
            <u:BrowseResponse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1">
              <Result>\(didl)</Result>
              <NumberReturned>250</NumberReturned>
              <TotalMatches>250</TotalMatches>
            </u:BrowseResponse>
          </s:Body>
        </s:Envelope>
        """

        WaveF4MockHTTPProtocol.install(host: host) { _ in
            (200, ["Content-Type": "text/xml; charset=utf-8"], Data(soap.utf8))
        }

        let source = UPnPSource(sourceID: "upnp-\(UUID().uuidString)") {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [WaveF4MockHTTPProtocol.self]
            return config
        }
        await source.registerServerForTesting(id: "srv-1", controlURL: URL(string: "https://\(host)/ctl")!)

        let rootItems = try await source.listFiles(at: "/")
        let serverPath = try XCTUnwrap(rootItems.first?.path)
        var uniqueSongIDs = Set<String>()
        let stream = try await source.scanSongs(from: serverPath)
        for try await scanned in stream { uniqueSongIDs.insert(scanned.song.id) }
        XCTAssertEqual(uniqueSongIDs.count, 250)
    }

    // MARK: - PV-31 CloudDriveBoundedCache, Drime bounded BFS & stale URL retry

    func testCloudDriveBoundedCacheEnforcesCapacity() {
        var cache = CloudDriveBoundedCache<String, Int>(capacity: 3)
        cache["a"] = 1
        cache["b"] = 2
        cache["c"] = 3
        XCTAssertEqual(cache.count, 3)

        cache["d"] = 4
        XCTAssertEqual(cache.count, 3)
        XCTAssertNil(cache["a"], "Oldest slot should be evicted")
        XCTAssertEqual(cache["d"], 4)
    }

    func testDrimeFileEntryBoundsBFSFolderWalkAndRefreshesStaleMediaURL() async throws {
        let host = "app.drime.cloud"
        let listedFolders = LockedArray<String>()
        let mediaPaths = LockedArray<String>()

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaveF4MockHTTPProtocol.self]
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            WaveF4MockHTTPProtocol.remove(host: host)
        }

        WaveF4MockHTTPProtocol.install(host: host) { request in
            let url = request.url!
            if url.path.contains("/api/v1/drive/file-entries") {
                let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let parentId = comps?.queryItems?.first(where: { $0.name == "parentIds" })?.value ?? "root"
                listedFolders.append(parentId)
                let nextIdx = listedFolders.count
                // Every folder lists 2 child folders and never contains "999999".
                let json = """
                {
                  "current_page": 1,
                  "last_page": 1,
                  "data": [
                    {"id": \(nextIdx * 10 + 1), "name": "DirA", "type": "folder", "parent_id": \(parentId == "root" ? "null" : parentId)},
                    {"id": \(nextIdx * 10 + 2), "name": "DirB", "type": "folder", "parent_id": \(parentId == "root" ? "null" : parentId)},
                    {"id": 777, "name": "song.flac", "type": "audio", "file_size": 8, "url": "https://\(host)/media/fresh-777"}
                  ]
                }
                """
                return (200, ["Content-Type": "application/json"], Data(json.utf8))
            }
            mediaPaths.append(url.path)
            if url.path == "/media/fresh-777" {
                return (
                    206,
                    ["Content-Type": "audio/flac", "Content-Range": "bytes 0-7/8"],
                    Data("ABCDEFGH".utf8)
                )
            }
            return (403, ["Content-Type": "text/plain"], Data("Expired".utf8))
        }

        let source = DrimeSource(
            sourceID: "drime-\(UUID().uuidString)",
            session: session,
            mediaSession: session,
            tokenProvider: { "tok" }
        )

        // 1. BFS crawl stops strictly at maxVisitedFolders = 3 instead of crawling forever.
        do {
            _ = try await source.fileEntry(for: "999999", token: "tok", maxVisitedFolders: 3, maxPages: 10)
            XCTFail("Missing entry should fail after bounded BFS")
        } catch CloudDriveError.fileNotFound {
            XCTAssertLessThanOrEqual(listedFolders.count, 3)
        }

        // 2. End-to-end stale URL retry: cached stale URL returns 403 -> evicts cache -> fresh listing -> 206 succeeds.
        let seededJSON = #"{"status":"success","fileEntry":{"id":777,"name":"song.flac","type":"audio","file_size":8,"url":"https://app.drime.cloud/media/stale-777"}}"#
        let seeded = try DrimeAPIProtocol.decodeEntry(Data(seededJSON.utf8)).fileEntry
        await source.seedEntryForTesting(seeded)

        let audio = try await source.fetchRange(path: "777", offset: 0, length: 8)
        XCTAssertEqual(audio, Data("ABCDEFGH".utf8))
        XCTAssertEqual(mediaPaths.snapshot, ["/media/stale-777", "/media/fresh-777"])
        XCTAssertFalse(DrimeSource.isStaleMediaURLError(CloudDriveError.apiError(500, "Server Error")))
    }

    /// 没有目录索引的设备(Apple TV、曲库从别的设备同步来的)只能翻目录找文件:文件夹多也要找得到。
    /// 索引知道它原来在哪、却已经不在那里的,翻一小段就停。
    func testDrimeFindsFilesWithoutAnIndexAndStopsEarlyWithOne() async throws {
        let host = "app.drime.cloud"
        let listedFolders = LockedArray<String>()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaveF4MockHTTPProtocol.self]
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            WaveF4MockHTTPProtocol.remove(host: host)
        }
        // 根目录下 150 个文件夹,歌在最后一个里。
        WaveF4MockHTTPProtocol.install(host: host) { request in
            let query = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems
            let parentID = query?.first { $0.name == "parentIds" }?.value ?? "root"
            listedFolders.append(parentID)
            let rows: String
            switch parentID {
            case "root":
                rows = (1...150).map { #"{"id": \#(1_000 + $0), "name": "Folder \#($0)", "type": "folder", "parent_id": null}"# }
                    .joined(separator: ",")
            case "1150":
                rows = #"{"id": 4242, "name": "song.flac", "type": "audio", "file_size": 8, "parent_id": 1150}"#
            default:
                rows = ""
            }
            let json = #"{"current_page": 1, "last_page": 1, "data": [\#(rows)]}"#
            return (200, ["Content-Type": "application/json"], Data(json.utf8))
        }

        let unindexed = DrimeSource(sourceID: "drime-\(UUID().uuidString)", session: session, tokenProvider: { "tok" })
        let found = try await unindexed.fileEntry(for: "4242", token: "tok")
        XCTAssertEqual(found.name, "song.flac")
        XCTAssertGreaterThan(listedFolders.count, DrimeSource.defaultMaxLookupVisitedFolders)

        let before = listedFolders.count
        let indexed = DrimeSource(
            sourceID: "drime-\(UUID().uuidString)", session: session, parentLookup: { _, _ in "1001" }, tokenProvider: { "tok" }
        )
        do {
            _ = try await indexed.fileEntry(for: "4242", token: "tok")
            XCTFail("a file missing from its indexed folder must not trigger a walk through the whole drive")
        } catch CloudDriveError.fileNotFound {
            XCTAssertLessThanOrEqual(listedFolders.count - before, DrimeSource.defaultMaxLookupVisitedFolders + 1)
        }
    }

    // MARK: - PV-32 Subsonic rated-album ignored-offset, Airsonic SockJS heartbeat, Navidrome concurrent login

    func testSubsonicFetchRatedAlbumsStopsCleanlyWhenServerIgnoresOffset() async throws {
        let host = "sub-rated-\(UUID().uuidString.lowercased()).invalid"
        defer { WaveF4MockHTTPProtocol.remove(host: host) }
        let pageRequests = LockedCounter()

        // Generate 500 albums (a full page) returned identically on every offset!
        let albumEntries = (0..<SubsonicCatalogPagingPolicy.pageSize).map { i in
            #"{"id":"alb-\#(i)","userRating":5}"#
        }.joined(separator: ",")
        let albumsBody = #"{"subsonic-response":{"status":"ok","version":"1.16.1","albumList2":{"album":[\#(albumEntries)]}}}"#
        let pingBody = #"{"subsonic-response":{"status":"ok","version":"1.16.1","type":"navidrome","openSubsonic":true}}"#

        WaveF4MockHTTPProtocol.install(host: host) { request in
            let path = request.url?.path ?? ""
            if path.contains("ping") {
                return (200, ["Content-Type": "application/json"], Data(pingBody.utf8))
            }
            pageRequests.increment()
            return (200, ["Content-Type": "application/json"], Data(albumsBody.utf8))
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaveF4MockHTTPProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let source = SubsonicSource(
            sourceID: "sub-rated-\(UUID().uuidString)", sourceType: .navidrome, host: host, port: nil,
            useSsl: true, basePath: nil, username: "qa", password: "qa", session: session
        )

        let ratings = try await source.fetchRatedServerAlbums()
        XCTAssertEqual(ratings?.count, SubsonicCatalogPagingPolicy.pageSize)
        XCTAssertEqual(pageRequests.value, 2, "Must stop on the first repeated page instead of issuing 200 requests")
    }

    func testAirsonicTagEditorSurvivesMoreThanThreeSockJSHeartbeats() async throws {
        let host = "airsonic-hb-\(UUID().uuidString.lowercased()).invalid"
        defer { WaveF4MockHTTPProtocol.remove(host: host) }
        let xhrCount = LockedCounter()

        WaveF4MockHTTPProtocol.install(host: host) { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/login") && request.httpMethod == "GET" {
                let html = #"<input name="_csrf" value="tok1"/><meta name="_csrf_header" content="X-CSRF-TOKEN"/>"#
                return (200, ["Content-Type": "text/html"], Data(html.utf8))
            }
            if path.hasSuffix("/login") && request.httpMethod == "POST" {
                return (302, ["Location": "/index", "Set-Cookie": "JSESSIONID=abc"], Data())
            }
            if path.hasSuffix("/editTags") {
                let html = #"<script>stomp.send('/app/tags/edit')</script>"#
                return (200, ["Content-Type": "text/html"], Data(html.utf8))
            }
            if path.hasSuffix("/index") {
                let html = #"<meta name="_csrf" content="tok2"/><meta name="_csrf_header" content="X-CSRF-TOKEN"/>"#
                return (200, ["Content-Type": "text/html"], Data(html.utf8))
            }
            if path.hasSuffix("/xhr_send") {
                return (204, [:], Data())
            }
            if path.hasSuffix("/xhr") {
                let n = xhrCount.incrementAndGet()
                switch n {
                case 1: return (200, ["Content-Type": "text/plain"], Data("o\n".utf8))
                case 2: return (200, ["Content-Type": "text/plain"], Data(#"a["CONNECTED\nversion:1.2\n\n\u0000"]"#.utf8))
                case 3, 4, 5, 6:
                    // 4 SockJS heartbeats before the slow FLAC tag write completes!
                    return (200, ["Content-Type": "text/plain"], Data("h\n".utf8))
                default:
                    return (200, ["Content-Type": "text/plain"], Data(#"a["MESSAGE\nsubscription:primuse-tags\n\nUPDATED\u0000"]"#.utf8))
                }
            }
            return (200, [:], Data())
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaveF4MockHTTPProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = AirsonicTagEditorClient(
            baseURL: URL(string: "https://\(host)")!,
            username: "qa", password: "qa",
            session: session, tlsHostname: nil,
            pollTimeout: 5, maxPolls: 20
        )
        let values = AirsonicTagValues(title: "T", artist: "A", album: "Al", genre: "G", year: 2024, track: 1)
        try await client.edit(mediaFileID: 42, values: values)
        XCTAssertGreaterThanOrEqual(xhrCount.value, 7)
    }

    func testNavidromeConcurrentAdminLoginDeduplicatesIntoSingleAuthRequest() async throws {
        let host = "nav-admin-\(UUID().uuidString.lowercased()).invalid"
        defer { WaveF4MockHTTPProtocol.remove(host: host) }
        let loginCount = LockedCounter()

        let pingBody = #"{"subsonic-response":{"status":"ok","version":"1.16.1","type":"navidrome","openSubsonic":true}}"#
        let loginBody = #"{"token":"jwt-1","id":"u1","username":"qa","isAdmin":true}"#

        WaveF4MockHTTPProtocol.install(host: host) { request in
            let path = request.url?.path ?? ""
            if path.contains("ping") {
                return (200, ["Content-Type": "application/json"], Data(pingBody.utf8))
            }
            if path.hasSuffix("/auth/login") {
                loginCount.increment()
                Thread.sleep(forTimeInterval: 0.08)
                return (200, ["Content-Type": "application/json"], Data(loginBody.utf8))
            }
            return (200, ["Content-Type": "application/json"], Data("[]".utf8))
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaveF4MockHTTPProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let source = SubsonicSource(
            sourceID: "nav-race-\(UUID().uuidString)", sourceType: .navidrome, host: host, port: nil,
            useSsl: true, basePath: nil, username: "qa", password: "qa", session: session
        )
        try await source.connect()

        async let a = source.serverAdminAccess()
        async let b = source.serverAdminAccess()
        async let c = source.serverAdminAccess()
        let results = try await [a, b, c]
        XCTAssertEqual(results.compactMap(\.?.userID), ["u1", "u1", "u1"])
        XCTAssertEqual(loginCount.value, 1, "Concurrent admin requests must coalesce into one /auth/login call")
    }

    // MARK: - PV-33 QNAP cancellation temp-dir cleanup, Ugreen v2 download fixes, Jellyfin/Emby batch & HTML 200 guard

    func testQnapReplaceMetadataCleansStagingDirectoryEvenWhenTaskIsCancelled() async throws {
        let host = "qnap-cancel-\(UUID().uuidString.lowercased()).invalid"
        defer { WaveF4MockHTTPProtocol.remove(host: host) }
        let deletedPaths = LockedArray<String>()
        let uploadStarted = XCTestExpectation(description: "upload started")
        let fulfilled = LockedFlag()

        WaveF4MockHTTPProtocol.install(host: host) { request in
            let url = request.url!
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let funcParam = comps?.queryItems?.first(where: { $0.name == "func" })?.value ?? ""
            if url.path.contains("authLogin.cgi") {
                return (200, ["Content-Type": "application/json"], Data(#"{"authPassed":1,"authSid":"sid123"}"#.utf8))
            }
            if funcParam == "createdir" {
                return (200, ["Content-Type": "application/json"], Data(#"{"status":1}"#.utf8))
            }
            if funcParam == "upload" {
                if !fulfilled.get() {
                    fulfilled.set(true)
                    uploadStarted.fulfill()
                }
                Thread.sleep(forTimeInterval: 0.15)
                return (500, ["Content-Type": "application/json"], Data(#"{"status":0}"#.utf8))
            }
            if funcParam == "delete" {
                if let p = comps?.queryItems?.first(where: { $0.name == "path" })?.value,
                   let f = comps?.queryItems?.first(where: { $0.name == "file_name" })?.value {
                    deletedPaths.append("\(p)/\(f)")
                }
                return (200, ["Content-Type": "application/json"], Data(#"{"status":1,"success":true}"#.utf8))
            }
            return (200, ["Content-Type": "application/json"], Data(#"{"status":1,"datas":[]}"#.utf8))
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaveF4MockHTTPProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let tempAudio = FileManager.default.temporaryDirectory.appendingPathComponent("qnap-test-\(UUID().uuidString).flac")
        try Data(repeating: 0x11, count: 64).write(to: tempAudio)
        defer { try? FileManager.default.removeItem(at: tempAudio) }

        let source = QnapSource(
            sourceID: "qnap-\(UUID().uuidString)", host: host, port: 443, useSsl: true,
            username: "qa", password: "qa", session: session
        )
        let expected = EmbeddedMetadataRemoteFileState(fileSize: 64, modifiedDate: nil, revision: nil)
        let task = Task {
            try await source.replaceMetadataFile(at: "/Music/song.flac", with: tempAudio, expected: expected)
        }
        await fulfillment(of: [uploadStarted], timeout: 3.0)
        task.cancel()
        _ = await task.result

        XCTAssertTrue(
            deletedPaths.snapshot.contains(where: { $0.contains(".primuse-writeback-") }),
            "Staging temp dir must still be deleted on NAS even when caller Task is cancelled"
        )
    }

    func testUgreenRelativeDownloadURLAndTransientV2FailureDoesNotStickyDisable() async throws {
        // 1. Relative URL normalization (with and without leading slash, plus absolute URLs).
        XCTAssertEqual(
            UgreenAPI.resolveAbsoluteDownloadURL(dlUrl: "ugreen/v2/dl?k=1", baseURLString: "https://nas.local:9999")?.absoluteString,
            "https://nas.local:9999/ugreen/v2/dl?k=1"
        )
        XCTAssertEqual(
            UgreenAPI.resolveAbsoluteDownloadURL(dlUrl: "/ugreen/v2/dl?k=1", baseURLString: "https://nas.local:9999/")?.absoluteString,
            "https://nas.local:9999/ugreen/v2/dl?k=1"
        )
        XCTAssertEqual(
            UgreenAPI.resolveAbsoluteDownloadURL(dlUrl: "https://cdn.local/dl", baseURLString: "https://nas.local:9999")?.absoluteString,
            "https://cdn.local/dl"
        )
        XCTAssertEqual(
            UgreenAPI.resolveAbsoluteDownloadURL(dlUrl: "http-folder/file.flac", baseURLString: "https://nas.local:9999")?.absoluteString,
            "https://nas.local:9999/http-folder/file.flac"
        )

        // 2. Transient HTTP 500 on detectionPermissions must NOT sticky-disable v2 download.
        let rsaParams: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 1024,
        ]
        var keyErr: Unmanaged<CFError>?
        let privateKey = try XCTUnwrap(SecKeyCreateRandomKey(rsaParams as CFDictionary, &keyErr))
        let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(privateKey))
        let publicKeyDER = try XCTUnwrap(SecKeyCopyExternalRepresentation(publicKey, &keyErr) as Data?)
        let pubB64 = publicKeyDER.base64EncodedString()

        let host = "ugreen-v2-\(UUID().uuidString.lowercased()).invalid"
        defer { WaveF4MockHTTPProtocol.remove(host: host) }
        let detCalls = LockedCounter()

        WaveF4MockHTTPProtocol.install(host: host) { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/verify/check") {
                return (200, ["Content-Type": "application/json", "x-rsa-token": pubB64], Data("{}".utf8))
            }
            if path.hasSuffix("/verify/login") {
                let json = #"{"code":200,"data":{"token":"tok","token_id":"tid","public_key":"\#(pubB64)","uid":"1"}}"#
                return (200, ["Content-Type": "application/json"], Data(json.utf8))
            }
            if path.hasSuffix("/detectionPermissions") {
                let n = detCalls.incrementAndGet()
                if n == 1 {
                    return (500, ["Content-Type": "application/json"], Data(#"{"code":500}"#.utf8))
                }
                if n > 2 {
                    return (200, ["Content-Type": "application/json"], Data(#"{"code":403}"#.utf8))
                }
                return (200, ["Content-Type": "application/json"], Data(#"{"code":200}"#.utf8))
            }
            if path.hasSuffix("/getDownloadToken") {
                let json = #"{"code":200,"data":{"dl_url":"ugreen/v2/download/once?token=abc"}}"#
                return (200, ["Content-Type": "application/json"], Data(json.utf8))
            }
            return (404, [:], Data())
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaveF4MockHTTPProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let api = UgreenAPI(host: host, port: 443, useSsl: true, session: session)
        let login = await api.login(account: "qa", password: "pw")
        XCTAssertTrue(login.success)

        // Attempt 1 hits transient 500 -> falls back to v1 URL for this call only.
        let first = await api.downloadURL(path: "/Music/a.flac")
        XCTAssertTrue(first?.path.contains("/ugreen/v1/file/download") == true)

        // Attempt 2 must STILL try v2 (not permanently disabled!) and normalize relative dl_url.
        let second = await api.downloadURL(path: "/Music/a.flac")
        XCTAssertEqual(second?.absoluteString, "https://\(host):443/ugreen/v2/download/once?token=abc")

        // 3. 应答了却不给地址:这次退回 v1,紧接着的播放分片不再每个都去问一遍。
        for _ in 0..<3 {
            let refused = await api.downloadURL(path: "/Music/b.flac")
            XCTAssertTrue(refused?.path.contains("/ugreen/v1/file/download") == true)
        }
        XCTAssertEqual(detCalls.value, 3)
    }

    func testMediaServerStragglerBatchCapAndHTTP200HTMLValidation() async throws {
        XCTAssertLessThanOrEqual(MediaServerSource.maximumStragglerIDBatchSize, 100)

        let source = MediaServerSource(
            sourceID: "jf-\(UUID().uuidString)", kind: .jellyfin,
            host: "jellyfin.example.invalid", port: 443, useSsl: true, basePath: nil,
            username: "qa", secret: "api-key", authType: .apiKey,
            requestDataLoader: { request in
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/html; charset=utf-8"]
                )!
                return (Data("<!DOCTYPE html><html><body>Proxy Login</body></html>".utf8), response)
            }
        )
        do {
            _ = try await source.performRequest(path: "/Items/123", method: "DELETE")
            XCTFail("HTTP 200 HTML error page must be rejected on Jellyfin/Emby JSON API requests")
        } catch SourceError.connectionFailed {
            // Expected rejection.
        }
    }
}

// MARK: - Local test helpers

private extension DrimeSource {
    func seedEntryForTesting(_ entry: DrimeFileEntry) {
        entriesByID[entry.id] = entry
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ newValue: Bool) { lock.withLock { value = newValue } }
    func get() -> Bool { lock.withLock { value } }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
    func incrementAndGet() -> Int { lock.withLock { count += 1; return count } }
}

private final class LockedArray<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []
    var count: Int { lock.withLock { items.count } }
    var snapshot: [Element] { lock.withLock { items } }
    func append(_ element: Element) { lock.withLock { items.append(element) } }
}

private final class WaveF4MockHTTPProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (Int, [String: String], Data)
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handlers: [String: Handler] = [:]

    static func install(host: String, handler: @escaping Handler) {
        lock.withLock { handlers[host.lowercased()] = handler }
    }

    static func remove(host: String) {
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
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let (status, headers, data) = handler(request)
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty {
            client?.urlProtocol(self, didLoad: data)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
