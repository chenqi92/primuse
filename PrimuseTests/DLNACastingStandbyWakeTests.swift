import Foundation
import Network
import os
@testable import Primuse
@testable import PrimuseKit
import XCTest

@MainActor
final class DLNACastingStandbyWakeTests: XCTestCase {
    private var cleanups: [() -> Void] = []

    override func tearDown() async throws {
        for cleanup in cleanups.reversed() { cleanup() }
        cleanups = []
    }

    private func eventually(
        _ message: String,
        timeoutLoops: Int = 400,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        for _ in 0..<timeoutLoops {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTFail(message, line: line)
    }

    private func makePlayer() throws -> (player: AudioPlayerService, sampleFile: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dlna-standby-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "dlna-standby-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let sample = dir.appendingPathComponent("test.flac")
        try Data("fLaC-mock-bytes".utf8).write(to: sample)

        cleanups.append {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let player = AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: dir.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
        player.castingSession.standbyWakeTiming = RemoteRendererStandbyWakeTiming(
            pollInterval: .milliseconds(45),
            wakeWindowSeconds: 5,
            firstRetryDelaySeconds: 0.08,
            secondRetryDelaySeconds: 0.08,
            steadyRetryDelaySeconds: 0.08
        )
        return (player, sample)
    }

    /// 模拟安桥功放网络待机：前几次收到 SetAVTransportURI / Play 时还在开机，返回 701 或维持 STOPPED；
    /// 开机完成后无需用户再按下一首，自动重推 URI + Play 进入播放状态。
    func testStandbyAVRAutomaticallyRetriesAndStartsPlayingOnceBootFinishes() async throws {
        let avr = try MockStandbyAVRServer(initialStandbyPlayRejections: 2)
        let controlURL = try await avr.start()
        let (player, sampleFile) = try makePlayer()
        cleanups.append {
            player.castingPositionTask?.cancel()
            player.castingController = nil
            player.castingRenderer = nil
            avr.stop()
        }

        let song = Song(
            id: "local-flac-1",
            title: "Lossless Test",
            albumTitle: "Hi-Fi",
            artistName: "Primuse",
            duration: 180,
            fileFormat: .flac,
            filePath: sampleFile.path,
            sourceID: LocalImportService.sourceID
        )
        player.currentSong = song
        player.isPlaying = true

        let renderer = RemoteRenderer(
            udn: "uuid:onkyo-avr-test",
            friendlyName: "Onkyo TX-NR",
            host: "127.0.0.1",
            location: controlURL,
            avTransportControlURL: controlURL,
            lastSeen: Date()
        )

        await player.startCasting(to: renderer)
        // 首次 Play 被待机中的功放拒绝后，不应直接放弃，而应维持加载等待自动唤醒重试。
        XCTAssertTrue(player.isCastingMode)

        try await eventually("AVR finishes booting and automatic standby retry transitions to playing") {
            player.isPlaying && !player.isLoading && player.castingSession.rendererHasPlayedInSession
        }
        XCTAssertGreaterThanOrEqual(avr.playCommandCount, 3)
    }

    /// 首次投屏未出声（`isPlaying == false`）时，用户在投放面板再次点选同一台功放，仍会带上 `Play` 指令。
    func testReselectingSameRendererAfterStandbyDropSendsPlayAgain() async throws {
        let avr = try MockStandbyAVRServer(initialStandbyPlayRejections: 0)
        let controlURL = try await avr.start()
        let (player, sampleFile) = try makePlayer()
        cleanups.append {
            player.castingPositionTask?.cancel()
            player.castingController = nil
            player.castingRenderer = nil
            avr.stop()
        }

        let song = Song(
            id: "local-flac-2",
            title: "Retry Song",
            duration: 200,
            fileFormat: .flac,
            filePath: sampleFile.path,
            sourceID: LocalImportService.sourceID
        )
        let renderer = RemoteRenderer(
            udn: "uuid:onkyo-reselect",
            friendlyName: "Onkyo TX-RZ",
            host: "127.0.0.1",
            location: controlURL,
            avTransportControlURL: controlURL,
            lastSeen: Date()
        )

        // 模拟已经在投屏模式但此前没播起来（isPlaying == false, hasObservedPlayback == false）。
        player.currentSong = song
        player.castingRenderer = renderer
        player.castingController = RemoteRendererController(renderer: renderer)
        player.isPlaying = false
        player.isLoading = false
        player.castingObservedRendererPlayback = false

        await player.startCasting(to: renderer)
        try await eventually("Re-selecting the same stopped renderer sends Play and starts playing") {
            player.isPlaying && avr.playCommandCount >= 1
        }
    }
}

/// 进程内最小 UPnP AVTransport 桩服务：前 N 次 `Play` 模拟待机冷启动返回 `701 Transition not available`
/// 并保持 `NO_MEDIA_PRESENT`，之后模拟功放开机完成并切到 `PLAYING`。
private final class MockStandbyAVRServer: @unchecked Sendable {
    private struct State {
        var remainingPlayRejections: Int
        var currentURI = ""
        var transportState = "NO_MEDIA_PRESENT"
        var playCalls = 0
        var connections: [NWConnection] = []
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "PrimuseTests.MockStandbyAVR")
    private let state: OSAllocatedUnfairLock<State>

    var playCommandCount: Int { state.withLock { $0.playCalls } }

    init(initialStandbyPlayRejections: Int) throws {
        state = OSAllocatedUnfairLock(initialState: State(remainingPlayRejections: initialStandbyPlayRejections))
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            self.state.withLock { $0.connections.append(conn) }
            conn.start(queue: self.queue)
            self.receiveRequest(on: conn, buffer: Data())
        }
    }

    func start() async throws -> URL {
        listener.start(queue: queue)
        for _ in 0..<1_000 {
            if let port = listener.port?.rawValue, port > 0 {
                return try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/upnp/control/AVTransport1"))
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw URLError(.cannotCreateFile)
    }

    func stop() {
        listener.cancel()
        let conns = state.withLock {
            let list = $0.connections
            $0.connections.removeAll()
            return list
        }
        for c in conns { c.cancel() }
    }

    private func receiveRequest(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var acc = buffer
            if let chunk { acc.append(chunk) }
            if let fullText = Self.completeHTTPRequestText(from: acc) {
                let (status, xml) = self.handleSOAP(requestText: fullText)
                let bodyData = Data(xml.utf8)
                let header = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Internal Server Error")\r\n"
                    + "Content-Type: text/xml; charset=\"utf-8\"\r\n"
                    + "Content-Length: \(bodyData.count)\r\n"
                    + "Connection: close\r\n\r\n"
                var payload = Data(header.utf8)
                payload.append(bodyData)
                conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
                return
            }
            if isComplete || error != nil {
                conn.cancel()
                return
            }
            self.receiveRequest(on: conn, buffer: acc)
        }
    }

    private static func completeHTTPRequestText(from data: Data) -> String? {
        guard let separatorRange = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headerData = data[..<separatorRange.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        var expectedBodyLength = 0
        for line in headerText.split(separator: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                let digits = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                expectedBodyLength = Int(digits) ?? 0
            }
        }
        let bodyStart = separatorRange.upperBound
        guard data.count - bodyStart >= expectedBodyLength else { return nil }
        return String(data: data[..<(bodyStart + expectedBodyLength)], encoding: .utf8)
    }

    private func handleSOAP(requestText: String) -> (Int, String) {
        return state.withLock { s in
            if requestText.contains("#SetAVTransportURI\"") {
                if s.remainingPlayRejections > 0 {
                    // 待机唤醒途中收下请求但主解码模块尚未挂载 URI
                    s.currentURI = ""
                    s.transportState = "NO_MEDIA_PRESENT"
                } else {
                    if let start = requestText.range(of: "<CurrentURI>")?.upperBound,
                       let end = requestText.range(of: "</CurrentURI>")?.lowerBound,
                       start <= end {
                        s.currentURI = String(requestText[start..<end])
                    }
                    s.transportState = "STOPPED"
                }
                return (200, "<s:Envelope><s:Body><u:SetAVTransportURIResponse/></s:Body></s:Envelope>")
            }
            if requestText.contains("#Play\"") {
                s.playCalls += 1
                if s.remainingPlayRejections > 0 {
                    s.remainingPlayRejections -= 1
                    let fault = "<s:Envelope><s:Body><s:Fault><detail><UPnPError>"
                        + "<errorCode>701</errorCode><errorDescription>Transition not available</errorDescription>"
                        + "</UPnPError></detail></s:Fault></s:Body></s:Envelope>"
                    return (500, fault)
                }
                s.transportState = "PLAYING"
                return (200, "<s:Envelope><s:Body><u:PlayResponse/></s:Body></s:Envelope>")
            }
            if requestText.contains("#Stop\"") {
                if s.remainingPlayRejections == 0 {
                    s.transportState = "STOPPED"
                }
                return (200, "<s:Envelope><s:Body><u:StopResponse/></s:Body></s:Envelope>")
            }
            if requestText.contains("#GetMediaInfo\"") {
                return (200, "<s:Envelope><s:Body><CurrentURI>\(s.currentURI)</CurrentURI></s:Body></s:Envelope>")
            }
            if requestText.contains("#GetTransportInfo\"") {
                return (200, "<s:Envelope><s:Body><CurrentTransportState>\(s.transportState)</CurrentTransportState></s:Body></s:Envelope>")
            }
            if requestText.contains("#GetPositionInfo\"") {
                let rel = s.transportState == "PLAYING" ? "00:00:02" : "00:00:00"
                return (200, "<s:Envelope><s:Body><RelTime>\(rel)</RelTime><TrackDuration>00:03:00</TrackDuration><TrackURI>\(s.currentURI)</TrackURI></s:Body></s:Envelope>")
            }
            return (200, "<s:Envelope><s:Body/></s:Envelope>")
        }
    }
}
