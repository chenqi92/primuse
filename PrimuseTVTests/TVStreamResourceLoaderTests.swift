#if os(tvOS)
import AVFoundation
import Foundation
import Network
import PrimuseKit
import XCTest
@testable import PrimuseTV

final class TVStreamResourceLoaderTests: XCTestCase, @unchecked Sendable {
    func testHTTPSQuotaStopsLaterAssetsButKeepsAccountsIndependent() async throws {
        for status in [429, 503] {
            let fixture = PlaybackHTTPFixture(status: status)
            PlaybackHTTPProtocol.lock.withLock { PlaybackHTTPProtocol.fixture = fixture }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [PlaybackHTTPProtocol.self]
            let endpoint = URL(string: "https://\(UUID().uuidString).invalid")!
            for path in ["/limited.wav", "/seek.wav"] {
                do { _ = try await duration(endpoint.appendingPathComponent(path), account: "reader", config: config)
                    XCTFail("A limited source must not become playable")
                } catch {
                    XCTAssertTrue(error.localizedDescription.count > 0)
                }
            }
            XCTAssertEqual(fixture.requests.count, 1, "A new AVAsset/Range must retain the endpoint/account cooldown")
            let result = try await duration(endpoint.appendingPathComponent("healthy.wav"), account: "other", config: config)
            XCTAssertEqual(result, 1, accuracy: 0.01)
            XCTAssertGreaterThan(fixture.requests.count, 1)
            let request = try XCTUnwrap(fixture.requests.first)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "PrimuseFixture")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://fixture.invalid/")
            XCTAssertNotNil(request.value(forHTTPHeaderField: "Range"))
        }
    }

    func testReleasingCancelledAssetLoaderStopsTransportWithoutReplay() async throws {
        let fixture = PlaybackHTTPFixture(status: 200, hold: true)
        let started = expectation(description: "range started")
        let stopped = expectation(description: "range cancelled")
        fixture.started = started; fixture.stopped = stopped
        PlaybackHTTPProtocol.lock.withLock { PlaybackHTTPProtocol.fixture = fixture }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PlaybackHTTPProtocol.self]
        let url = URL(string: "https://\(UUID().uuidString).invalid/held.wav")!
        var loader: TVStreamResourceLoader? = TVStreamResourceLoader(realURL: url, headers: [:], fileExtension: "wav", sessionConfiguration: config)
        let asset = AVURLAsset(url: try XCTUnwrap(TVStreamResourceLoader.maskedURL(from: url)))
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "PlaybackCancellation"))
        let pending = Task { try await asset.load(.duration) }
        defer { pending.cancel(); asset.cancelLoading(); withExtendedLifetime(loader) {} }
        await fulfillment(of: [started], timeout: 5)
        asset.cancelLoading()
        // AVFoundation may retain resource loading after cancelling a property
        // load. Match the player's replacement of its old loader on a track change.
        asset.resourceLoader.setDelegate(nil, queue: nil)
        loader = nil
        do { _ = try await pending.value; XCTFail("Cancelled asset completed") } catch {}
        await fulfillment(of: [stopped], timeout: 5)
        XCTAssertEqual(fixture.requests.count, 1)
    }

    @MainActor
    func testTrustedPlainHTTPRedirectRetainsQuotaAndHeaders() async throws {
        let fixture = PlaybackHTTPFixture(status: 503)
        let server = try PlaybackLoopbackServer(fixture: fixture)
        let port = try await server.start()
        defer { server.stop() }
        // An IPv4-mapped IPv6 loopback address selects the explicit-trust transport
        // without external DNS, certificates or Internet traffic.
        let endpoint = URL(string: "http://[::ffff:127.0.0.1]:\(port)")!
        XCTAssertTrue(StreamResolverHTTPTransport.requiresPlainHTTPTransport(endpoint))
        let key = "primuse.tv.insecure-http-endpoints.v1"
        let previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set([try XCTUnwrap(NetworkEndpointIdentity(url: endpoint)).key], forKey: key)
        defer { if let previous { UserDefaults.standard.set(previous, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        for path in ["redirect.wav", "seek.wav"] {
            do { _ = try await duration(endpoint.appendingPathComponent(path), account: "reader", config: .ephemeral)
                XCTFail("The redirected service cooldown must stop subsequent ranges")
            } catch {}
        }
        XCTAssertEqual(fixture.requests.count, 2, "Only the redirect and rejected range may reach the loopback server")
        let redirected = try XCTUnwrap(fixture.requests.last)
        XCTAssertEqual(redirected.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        XCTAssertEqual(redirected.value(forHTTPHeaderField: "User-Agent"), "PrimuseFixture")
        XCTAssertEqual(redirected.value(forHTTPHeaderField: "Referer"), "https://fixture.invalid/")
        let result = try await duration(endpoint.appendingPathComponent("healthy.wav"), account: "other", config: .ephemeral)
        XCTAssertEqual(result, 1, accuracy: 0.01)
    }

    func testLargeSeededWAVUsesBoundedRangesAndRecoversMidChunkTimeout() async throws {
        let wave = PlaybackHTTPFixture.makeWave(pcmBytes: 5 * 1_024 * 1_024)
        let fixture = PlaybackHTTPFixture(status: 206, customWave: wave, failOnceWithPartialAtCall: 1)
        PlaybackHTTPProtocol.lock.withLock { PlaybackHTTPProtocol.fixture = fixture }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PlaybackHTTPProtocol.self]
        let url = URL(string: "https://\(UUID().uuidString).invalid/album/CDImage.wav")!
        let seed = TVPlaybackSeed(
            head: wave.prefix(256 * 1_024), tail: Data(),
            totalLength: Int64(wave.count), contentTypeIdentifier: "com.microsoft.waveform-audio"
        )
        let loader = TVStreamResourceLoader(
            realURL: url, headers: [:], fileExtension: "wav",
            seed: seed, transferSourceID: "alist", sessionConfiguration: config
        )
        let asset = AVURLAsset(url: try XCTUnwrap(TVStreamResourceLoader.maskedURL(from: url)))
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "PlaybackChunkedWAV"))
        defer { asset.cancelLoading(); withExtendedLifetime(loader) {} }

        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: nil)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var decodedBytes = 0
        while let sample = output.copyNextSampleBuffer() {
            decodedBytes += CMSampleBufferGetTotalSampleSize(sample)
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertEqual(decodedBytes, 5 * 1_024 * 1_024)

        let ranges = fixture.requests.compactMap { $0.value(forHTTPHeaderField: "Range") }
        XCTAssertFalse(ranges.isEmpty)
        for header in ranges {
            XCTAssertFalse(header.hasSuffix("-"), "Seeded VOD WAV must not issue open-ended Range: \(header)")
            let parts = header.dropFirst(6).split(separator: "-")
            if parts.count == 2, let start = Int(parts[0]), let end = Int(parts[1]) {
                XCTAssertLessThanOrEqual(end - start + 1, Int(TVStreamChunkWindowPolicy.streamingChunkBytes))
            }
        }
        XCTAssertTrue(fixture.didInjectPartialFailure, "Transient mid-chunk timeout must be exercised and retried")
    }

    @MainActor
    func testSameMediaCUETransitionsReuseAVPlayerItemAndClearOnFailure() async throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cue-reuse-\(UUID().uuidString).wav")
        try PlaybackHTTPFixture.makeWave(pcmBytes: 64_000).write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let engine = TVAudioEngine(managesSystemPlayback: false)
        defer { engine.releaseAuxiliaryPlayback() }
        let mediaKey = "alist|/Album/CDImage.wav|64044"

        engine.prepareForSelection(startAt: 0, preservingMediaKey: mediaKey)
        engine.load(
            url: tempURL, fileExtension: "wav", title: "Track 1", artist: "Artist", album: "Album",
            duration: 2.0, isVideo: false, cueStartTime: 0, cueEndTime: 2.0, mediaKey: mediaKey
        )
        for _ in 0..<80 where engine.displayPlayer.currentItem?.status != .readyToPlay {
            try await Task.sleep(for: .milliseconds(25))
        }
        let firstItem = try XCTUnwrap(engine.displayPlayer.currentItem)
        XCTAssertEqual(firstItem.status, .readyToPlay)

        engine.prepareForSelection(startAt: 0, preservingMediaKey: mediaKey)
        XCTAssertFalse(engine.hasPreparedAudio, "Parked item must not block preparation failure before retargeting")
        XCTAssertTrue(engine.retargetParkedAVPlayerItem(
            mediaKey: mediaKey, title: "Track 2", artist: "Artist", album: "Album",
            duration: 2.0, cueStartTime: 2.0, cueEndTime: 4.0
        ))
        XCTAssertTrue(engine.displayPlayer.currentItem === firstItem)
        engine.startPlayback(at: 0, autoPlay: false)
        for _ in 0..<80 where engine.status == .loading {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(engine.status, .paused)
        XCTAssertEqual(firstItem.forwardPlaybackEndTime.seconds, 4.0, accuracy: 0.05)

        // Backward jump from Track 2 (physical ~2.0s) back to Track 1 (physical 0.0s..2.0s).
        engine.prepareForSelection(startAt: 0, preservingMediaKey: mediaKey)
        XCTAssertTrue(engine.retargetParkedAVPlayerItem(
            mediaKey: mediaKey, title: "Track 1", artist: "Artist", album: "Album",
            duration: 2.0, cueStartTime: 0, cueEndTime: 2.0
        ))
        engine.startPlayback(at: 0, autoPlay: false)
        for _ in 0..<80 where engine.status == .loading {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(firstItem.currentTime().seconds, 0, accuracy: 0.1)
        XCTAssertEqual(firstItem.forwardPlaybackEndTime.seconds, 2.0, accuracy: 0.05)

        // If the next selection fails during preparation, the parked item is torn down cleanly.
        engine.prepareForSelection(startAt: 0, preservingMediaKey: mediaKey)
        engine.failPreparation("Network timeout")
        XCTAssertEqual(engine.status, .failed("Network timeout"))
        XCTAssertNil(engine.displayPlayer.currentItem)
    }

    /// 整轨里一首自然放完、下一首接着用同一个 item 时，上一首到点的结束通知晚一步送到，不能再往后跳一首。
    @MainActor
    func testNaturalCUETrackEndOnReusedItemAdvancesOnlyOnce() async throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cue-end-\(UUID().uuidString).wav")
        try PlaybackHTTPFixture.makeWave(pcmBytes: 64_000).write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let engine = TVAudioEngine(managesSystemPlayback: false)
        defer { engine.releaseAuxiliaryPlayback() }
        let mediaKey = "alist|/Album/CDImage.wav|64044"
        final class Ends { var count = 0 }
        let ends = Ends()
        engine.onEnded = { [weak engine] in
            ends.count += 1
            guard ends.count == 1, let engine else { return }
            // 和协调器一样：在结束回调里就让同一个 item 接着放下一首。
            engine.prepareForSelection(startAt: 0, preservingMediaKey: mediaKey)
            XCTAssertTrue(engine.retargetParkedAVPlayerItem(
                mediaKey: mediaKey, title: "Track 2", artist: "Artist", album: "Album",
                duration: 3.0, cueStartTime: 1.0, cueEndTime: 4.0
            ))
            engine.startPlayback(at: 0, autoPlay: true)
        }

        engine.prepareForSelection(startAt: 0, preservingMediaKey: mediaKey)
        engine.load(
            url: tempURL, fileExtension: "wav", title: "Track 1", artist: "Artist", album: "Album",
            duration: 1.0, isVideo: false, cueStartTime: 0, cueEndTime: 1.0, mediaKey: mediaKey
        )
        for _ in 0..<80 where engine.displayPlayer.currentItem?.status != .readyToPlay {
            try await Task.sleep(for: .milliseconds(25))
        }
        engine.startPlayback(at: 0, autoPlay: true)
        for _ in 0..<200 where ends.count == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(ends.count, 1, "Track 1 must end once")
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(ends.count, 1, "The late end of Track 1 must not skip Track 2")
    }

    func testCrossOriginCDNRedirectRecoversExpiredNodeWithoutPoisoningOriginQuota() async throws {
        let fixture = CrossOriginCDNFixture()
        CrossOriginCDNProtocol.lock.withLock { CrossOriginCDNProtocol.fixture = fixture }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CrossOriginCDNProtocol.self]
        let origin = URL(string: "https://alist-\(UUID().uuidString).invalid")!
        let account = "alist-\(UUID().uuidString)"

        // 1. First song's initial 302 points to http://cdn-dead.example:80 (403); retry mints fresh 302 -> healthy CDN.
        let recoveredDuration = try await duration(
            origin.appendingPathComponent("dav/Album/01.wav"), account: account, config: config
        )
        XCTAssertEqual(recoveredDuration, 1, accuracy: 0.01)

        let cdnRequests = fixture.requests.filter { $0.url?.host?.contains("cdn-") == true }
        XCTAssertGreaterThanOrEqual(cdnRequests.count, 2)
        let firstCDN = try XCTUnwrap(cdnRequests.first { $0.url?.host == "cdn-dead.example" })
        XCTAssertEqual(firstCDN.url?.scheme, "https", "Public port-80 CDN redirect must upgrade to HTTPS for tvOS ATS")
        for req in cdnRequests {
            XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"), "Origin credentials must not leak to CDN")
            XCTAssertNil(req.value(forHTTPHeaderField: "Referer"), "Origin Referer must not leak to CDN")
        }

        // 2. A dead cross-origin CDN returning 503 Retry-After must NOT poison AList's origin quota for other tracks.
        do {
            _ = try await duration(origin.appendingPathComponent("dav/Album/broken-cdn.wav"), account: account, config: config)
            XCTFail("Broken CDN track must fail")
        } catch {}
        let nextTrackDuration = try await duration(
            origin.appendingPathComponent("dav/Album/02.wav"), account: account, config: config
        )
        XCTAssertEqual(nextTrackDuration, 1, accuracy: 0.01)
    }

    func testWAVPrefixFetcherUpgradesCDNRedirectAndReacquiresOnDeadNode() async throws {
        let fixture = CrossOriginCDNFixture()
        CrossOriginCDNProtocol.lock.withLock { CrossOriginCDNProtocol.fixture = fixture }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CrossOriginCDNProtocol.self]
        let session = URLSession(configuration: config, delegate: RedirectTestDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let url = URL(string: "https://alist-\(UUID().uuidString).invalid/dav/Album/Probe.wav")!
        let stream = ResolvedStream(url: url, headers: [
            "Authorization": "Basic YWxpc3Q6cGFzcw==",
            "Cookie": "alist_token=secret",
        ])
        let fetched = try await TVWAVPrefixFetcher.fetchHTTPPrefix(
            stream, maximumLength: 256 * 1_024, session: session, redirectMode: .media
        )
        XCTAssertFalse(fetched.isWholeResource)
        XCTAssertEqual(fetched.totalLength, Int64(PlaybackHTTPFixture.wave.count))

        let mediaKey = "probe-test-\(UUID().uuidString)"
        let seedKey = "seed-test-\(UUID().uuidString)"
        let classified = TVWAVPrefixFetcher.classifyAndCache(
            prefix: fetched.data, totalLength: fetched.totalLength,
            expectedFileSize: Int64(PlaybackHTTPFixture.wave.count),
            mediaKey: mediaKey, seedKey: seedKey, nextSongKey: seedKey
        )
        XCTAssertEqual(classified.outcome, .pcm)
        XCTAssertEqual(RemoteWAVProbeCache.shared.entry(for: mediaKey)?.outcome, .pcm)
        XCTAssertNotNil(TVPlaybackPrefetchStore.shared.seed(for: seedKey))

        let cdnReqs = fixture.requests.filter { $0.url?.host?.contains("cdn-") == true }
        for req in cdnReqs {
            XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(req.value(forHTTPHeaderField: "Cookie"))
        }
    }

    private func duration(_ url: URL, account: String, config: URLSessionConfiguration) async throws -> Double {
        let loader = TVStreamResourceLoader(realURL: url,
            headers: ["Authorization": "Bearer fixture", "User-Agent": "PrimuseFixture", "Referer": "https://fixture.invalid/"],
            fileExtension: "wav", transferSourceID: account, sessionConfiguration: config)
        let asset = AVURLAsset(url: try XCTUnwrap(TVStreamResourceLoader.maskedURL(from: url)))
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "PlaybackFixture"))
        defer { asset.cancelLoading(); withExtendedLifetime(loader) {} }
        return try await asset.load(.duration).seconds
    }
}

private final class PlaybackHTTPFixture: @unchecked Sendable {
    let status: Int
    let hold: Bool
    let customWave: Data?
    let failOnceWithPartialAtCall: Int?
    var started: XCTestExpectation?
    var stopped: XCTestExpectation?
    private let lock = NSLock()
    private var captured: [URLRequest] = []
    private var dataCallCount = 0
    private(set) var didInjectPartialFailure = false
    var requests: [URLRequest] { lock.withLock { captured } }
    init(status: Int, hold: Bool = false, customWave: Data? = nil, failOnceWithPartialAtCall: Int? = nil) {
        self.status = status; self.hold = hold
        self.customWave = customWave; self.failOnceWithPartialAtCall = failOnceWithPartialAtCall
    }
    func reply(_ request: URLRequest) -> (Int, [String: String], Data, Bool) {
        let shouldFailMidway: Bool = lock.withLock {
            captured.append(request)
            dataCallCount += 1
            if let target = failOnceWithPartialAtCall, dataCallCount == target, !didInjectPartialFailure {
                didInjectPartialFailure = true
                return true
            }
            return false
        }
        if request.url!.path.contains("redirect") { return (302, ["Location": "/limited.wav"], Data(), false) }
        guard !request.url!.path.contains("limited") else { return (status, ["Retry-After": "3600"], Data(), false) }
        let wave = customWave ?? Self.wave
        let range = request.value(forHTTPHeaderField: "Range")?.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        let start = range.flatMap { Int($0[0]) } ?? 0
        guard start < wave.count else { return (416, ["Content-Range": "bytes */\(wave.count)", "Content-Length": "0"], Data(), false) }
        let end = min(range.flatMap { $0.count > 1 && !$0[1].isEmpty ? Int($0[1]) : nil } ?? (wave.count - 1), wave.count - 1)
        let bytes = wave.subdata(in: start..<(end + 1))
        return (
            206,
            ["Content-Type": "audio/wav", "Content-Range": "bytes \(start)-\(end)/\(wave.count)", "Content-Length": String(bytes.count)],
            bytes,
            shouldFailMidway
        )
    }
    static let wave: Data = makeWave(pcmBytes: 8000)
    static func makeWave(pcmBytes: Int) -> Data {
        var data = Data("RIFF".utf8)
        func number<T: FixedWidthInteger>(_ n: T) { var value = n.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        number(UInt32(36 + pcmBytes)); data.append(Data("WAVEfmt ".utf8)); number(UInt32(16)); number(UInt16(1)); number(UInt16(1))
        number(UInt32(8000)); number(UInt32(8000)); number(UInt16(1)); number(UInt16(8)); data.append(Data("data".utf8)); number(UInt32(pcmBytes))
        data.append(Data(repeating: 128, count: pcmBytes)); return data
    }
}

private final class PlaybackHTTPProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var fixture: PlaybackHTTPFixture?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let fixture = Self.lock.withLock { Self.fixture! }
        let (status, headers, data, failMidway) = fixture.reply(request)
        fixture.started?.fulfill()
        if fixture.hold { return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        if failMidway, data.count > 4096 {
            client?.urlProtocol(self, didLoad: data.prefix(4096))
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { Self.lock.withLock { Self.fixture }?.stopped?.fulfill() }
}
private final class PlaybackLoopbackServer: @unchecked Sendable {
    private let fixture: PlaybackHTTPFixture
    private let listener: NWListener
    private let queue = DispatchQueue(label: "PlaybackLoopbackServer")
    private let lock = NSLock()
    private var started = false
    private var connections: [NWConnection] = []
    init(fixture: PlaybackHTTPFixture) throws {
        self.fixture = fixture
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters, on: .any)
    }
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                let result: Result<UInt16, Error>
                switch state {
                case .ready: guard let port = self.listener.port else { return }; result = .success(port.rawValue)
                case .failed(let error): result = .failure(error)
                default: return
                }
                let resume = self.lock.withLock { if self.started { return false }; self.started = true; return true }
                if resume { continuation.resume(with: result) }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                self.lock.withLock { self.connections.append(connection) }
                connection.start(queue: self.queue)
                self.receive(connection, bytes: Data())
            }
            listener.start(queue: queue)
        }
    }
    func stop() {
        listener.cancel()
        lock.withLock { connections }.forEach { $0.cancel() }
    }
    private func receive(_ connection: NWConnection, bytes: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { connection.cancel(); return }
            var bytes = bytes; bytes.append(data ?? Data())
            if let end = bytes.range(of: Data("\r\n\r\n".utf8)) {
                let lines = String(decoding: bytes[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let first = lines[0].split(separator: " ")
                guard first.count >= 2 else { connection.cancel(); return }
                var request = URLRequest(url: URL(string: "http://127.0.0.1" + first[1])!)
                for line in lines.dropFirst() {
                    guard let index = line.firstIndex(of: ":") else { continue }
                    request.setValue(line[line.index(after: index)...].trimmingCharacters(in: .whitespaces), forHTTPHeaderField: String(line[..<index]))
                }
                let (status, fields, body, _) = self.fixture.reply(request)
                var headers = fields
                headers["Content-Length"] = String(body.count)
                headers["Connection"] = "close"
                var response = "HTTP/1.1 \(status) Fixture\r\n"
                for (name, value) in headers { response += "\(name): \(value)\r\n" }
                var payload = Data((response + "\r\n").utf8); payload.append(body)
                connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            guard !done, error == nil, bytes.count < 65536 else { connection.cancel(); return }
            self.receive(connection, bytes: bytes)
        }
    }
}

private final class RedirectTestDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        TVMediaRedirectHandler.handleRedirect(
            task: task, response: response, newRequest: request, allowNonReadFallback: true, completionHandler: completionHandler
        )
    }
}

private final class CrossOriginCDNFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var captured: [URLRequest] = []
    private var originHitsByPath: [String: Int] = [:]
    var requests: [URLRequest] { lock.withLock { captured } }

    func reply(_ request: URLRequest) -> (Int, [String: String], Data) {
        let url = request.url!
        let hitCount: Int = lock.withLock {
            captured.append(request)
            let next = (originHitsByPath[url.path] ?? 0) + 1
            originHitsByPath[url.path] = next
            return next
        }
        if url.host?.hasPrefix("alist-") == true {
            if url.path.hasSuffix("broken-cdn.wav") {
                return (302, ["Location": "https://cdn-throttled.example/broken.wav"], Data())
            }
            if (url.path.hasSuffix("01.wav") || url.path.hasSuffix("Probe.wav")) && hitCount == 1 {
                return (302, ["Location": "http://cdn-dead.example:80/expired.wav"], Data())
            }
            return (302, ["Location": "https://cdn-healthy.example/good.wav"], Data())
        }
        if url.host == "cdn-dead.example" {
            return (403, ["Content-Type": "application/xml"], Data("ExpiredToken".utf8))
        }
        if url.host == "cdn-throttled.example" {
            return (503, ["Retry-After": "3600"], Data())
        }
        let wave = PlaybackHTTPFixture.wave
        let range = request.value(forHTTPHeaderField: "Range")?.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        let start = range.flatMap { Int($0[0]) } ?? 0
        guard start < wave.count else { return (416, ["Content-Range": "bytes */\(wave.count)", "Content-Length": "0"], Data()) }
        let end = min(range.flatMap { $0.count > 1 && !$0[1].isEmpty ? Int($0[1]) : nil } ?? (wave.count - 1), wave.count - 1)
        let bytes = wave.subdata(in: start..<(end + 1))
        return (206, ["Content-Type": "audio/wav", "Content-Range": "bytes \(start)-\(end)/\(wave.count)", "Content-Length": String(bytes.count)], bytes)
    }
}

private final class CrossOriginCDNProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var fixture: CrossOriginCDNFixture?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let fixture = Self.lock.withLock { Self.fixture! }
        let (status, headers, data) = fixture.reply(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        if [301, 302, 303, 307, 308].contains(status), let loc = headers["Location"],
           let nextURL = URL(string: loc, relativeTo: request.url)?.absoluteURL {
            var redirectReq = request
            redirectReq.url = nextURL
            client?.urlProtocol(self, wasRedirectedTo: redirectReq, redirectResponse: response)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
#endif
