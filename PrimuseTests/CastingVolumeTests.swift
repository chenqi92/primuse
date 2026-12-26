import Network
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// 投放到音箱时调的是音箱自己的音量(#81)。对着本机上一台假音箱,读音量、改音量、暂停都走真的 HTTP。
@MainActor
final class CastingVolumeTests: XCTestCase {
    private var cleanups: [() -> Void] = []

    override func tearDown() async throws {
        cleanups.reversed().forEach { $0() }
        cleanups = []
    }

    private func eventually(_ message: String, line: UInt = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(message, line: line)
    }

    private func makePlayer() throws -> AudioPlayerService {
        let suite = "casting-volume-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        cleanups.append {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        return AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            audioEngine: AudioEngine(volumeDefaults: defaults, outputDefaults: defaults),
            activateAudioSession: { _ in XCTFail("These tests must not start audio") }
        )
    }

    private func start(_ speaker: FakeSpeaker, controllable: Bool = true) async throws -> RemoteRenderer {
        let address = try await speaker.start()
        cleanups.append { speaker.stop() }
        return RemoteRenderer(
            udn: "speaker", friendlyName: "Speaker", host: "127.0.0.1", location: address.appendingPathComponent("device.xml"),
            avTransportControlURL: address.appendingPathComponent("av"),
            renderingControlControlURL: controllable ? address.appendingPathComponent("rc") : nil, lastSeen: Date()
        )
    }

    private func cast(_ player: AudioPlayerService, to renderer: RemoteRenderer) {
        player.castingRenderer = renderer
        player.castingController = RemoteRendererController(renderer: renderer)
        cleanups.append {
            player.castingController = nil
            player.castingRenderer = nil
        }
    }

    /// 音量条先显示音箱现在多响,拖动调的是它;应用自己的音量不动,停了投放还是原来那么响。
    func testVolumeControlsMoveTheSpeakerAndLeaveTheAppsOwnVolumeAlone() async throws {
        let speaker = try FakeSpeaker(volume: 30), player = try makePlayer()
        player.setPlaybackVolume(0.8)
        cast(player, to: try await start(speaker))
        XCTAssertNil(player.playbackVolume)
        try await eventually("read the speaker's volume") { player.playbackVolume == 0.3 }

        player.setPlaybackVolume(0.42)
        XCTAssertEqual(player.playbackVolume, 0.42)
        try await eventually("sent to the speaker") { speaker.volume == 42 }
        player.adjustPlaybackVolume(by: 0.05)
        try await eventually("one step louder") { speaker.volume == 47 }
        XCTAssertEqual(player.audioEngine.userVolume, 0.8)

        player.castingController = nil
        XCTAssertNil(player.castingVolume)
        XCTAssertEqual(player.playbackVolume, 0.8)
        player.setPlaybackVolume(0.6)
        XCTAssertEqual(player.audioEngine.userVolume, 0.6)
        XCTAssertEqual(speaker.commands, ["volume 42", "volume 47"])
    }

    /// 还没读到音箱多响时一动也不能动:不知道从哪儿起,一发就可能突然很大声。
    func testNothingIsSentBeforeTheSpeakersVolumeIsKnown() async throws {
        let speaker = try FakeSpeaker(volume: 20), player = try makePlayer()
        cast(player, to: try await start(speaker))
        player.setPlaybackVolume(1)
        player.adjustPlaybackVolume(by: 0.05)
        try await eventually("read the speaker's volume") { player.playbackVolume == 0.2 }
        XCTAssertEqual(speaker.commands, [])

        let silent = try FakeSpeaker(volume: 20), other = try makePlayer()
        cast(other, to: try await start(silent, controllable: false))
        try await Task.sleep(for: .milliseconds(200))
        other.setPlaybackVolume(1)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(other.playbackVolume)
        XCTAssertEqual(silent.commands, [])
    }

    /// 有的音箱按 0…30 算:滑到一半是 15,滑到头是 30,不能照百分比发 50、100。
    func testASpeakerCountingInItsOwnStepsIsSentThoseSteps() async throws {
        let speaker = try FakeSpeaker(volume: 6, maximum: 30)
        let volume = CastingVolume(RemoteRendererController(renderer: try await start(speaker)))
        try await eventually("read the speaker's volume") { volume.level == 0.2 }
        volume.set(0.5)
        try await eventually("half way") { speaker.volume == 15 }
        volume.set(1)
        try await eventually("its maximum") { speaker.volume == 30 }
        XCTAssertEqual(speaker.commands, ["volume 15", "volume 30"])
    }

    /// 一路拖过去:音箱跟着变,但不会每动一点就发一次,最后停在哪就是哪。
    func testDraggingDoesNotFloodTheSpeakerAndEndsWhereTheFingerDid() async throws {
        let speaker = try FakeSpeaker(volume: 10)
        let volume = CastingVolume(RemoteRendererController(renderer: try await start(speaker)))
        try await eventually("read the speaker's volume") { volume.level == 0.1 }
        for step in 11...70 {
            volume.set(Float(step) / 100)
            try await Task.sleep(for: .milliseconds(8))
        }
        try await eventually("the last value arrived") { speaker.volume == 70 }
        XCTAssertGreaterThan(speaker.commands.count, 1, "the speaker follows while dragging")
        XCTAssertLessThan(speaker.commands.count, 20)
        XCTAssertEqual(speaker.commands.last, "volume 70")
    }

    /// 在音箱上拧旋钮,音量条跟着走;刚拖完的那一下不会被晚到的旧值拉回去。
    func testTheSliderFollowsTheKnobOnTheSpeaker() async throws {
        let speaker = try FakeSpeaker(volume: 10)
        let volume = CastingVolume(RemoteRendererController(renderer: try await start(speaker)), refreshInterval: .milliseconds(50))
        try await eventually("read the speaker's volume") { volume.level == 0.1 }
        speaker.volume = 25
        try await eventually("followed the knob") { volume.level == 0.25 }
        volume.set(0.4)
        for _ in 0..<30 {
            XCTAssertEqual(volume.level, 0.4)
            try await Task.sleep(for: .milliseconds(10))
        }
        speaker.volume = 5
        try await eventually("followed the knob again") { volume.level == 0.05 }
    }

    /// 静音记着原来多大;不是在这里静音的,先给一点小的。
    func testMuteReturnsToTheLevelBefore() async throws {
        let speaker = try FakeSpeaker(volume: 35)
        let volume = CastingVolume(RemoteRendererController(renderer: try await start(speaker)))
        try await eventually("read the speaker's volume") { volume.level == 0.35 }
        volume.toggleMute()
        try await eventually("muted") { speaker.volume == 0 }
        volume.toggleMute()
        try await eventually("back to where it was") { speaker.volume == 35 }

        let quiet = try FakeSpeaker(volume: 0)
        let other = CastingVolume(RemoteRendererController(renderer: try await start(quiet)))
        try await eventually("read the speaker's volume") { other.level == 0 }
        other.toggleMute()
        try await eventually("a quiet start") { quiet.volume == 10 }
    }

    /// 睡眠定时在音箱上也是慢慢变小;停下以后才把音量还给它,中间没有一下比原来更响。手机上应用自己的音量通常是满的,
    /// 以前到点会把它发给音箱,下一次放歌就是最大音量。
    func testTheSleepTimerFadesTheSpeakerAndGivesItsVolumeBackOnceItIsPaused() async throws {
        let speaker = try FakeSpeaker(volume: 40), player = try makePlayer()
        XCTAssertEqual(player.audioEngine.userVolume, 1)
        cast(player, to: try await start(speaker))
        try await eventually("read the speaker's volume") { player.playbackVolume == 0.4 }
        player.isPlaying = true
        player.scheduleSleep(until: Date().addingTimeInterval(1.2))
        cleanups.append { player.cancelSleep() }
        try await eventually("the timer ran out") { speaker.commands.contains("pause") && speaker.commands.last == "volume 40" }

        let commands = speaker.commands
        let pause = try XCTUnwrap(commands.firstIndex(of: "pause"))
        XCTAssertEqual(commands[(pause + 1)...], ["volume 40"])
        let faded = commands[..<pause].compactMap { Int($0.dropFirst("volume ".count)) }
        XCTAssertGreaterThan(faded.count, 1)
        XCTAssertEqual(faded, faded.sorted(by: >), "only ever quieter")
        XCTAssertLessThan(try XCTUnwrap(faded.first), 40)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.playbackVolume, 0.4)
        XCTAssertEqual(player.audioEngine.userVolume, 1)
    }

    /// 渐弱途中取消定时:音箱回到原来那么响。
    func testCancellingTheSleepTimerGivesTheSpeakerItsVolumeBack() async throws {
        let speaker = try FakeSpeaker(volume: 40), player = try makePlayer()
        cast(player, to: try await start(speaker))
        try await eventually("read the speaker's volume") { player.playbackVolume == 0.4 }
        player.isPlaying = true
        player.scheduleSleep(until: Date().addingTimeInterval(8))
        try await eventually("fading") { speaker.volume < 40 }
        player.cancelSleep()
        try await eventually("back to where it was") { speaker.volume == 40 }
        XCTAssertFalse(speaker.commands.contains("pause"))
        XCTAssertTrue(player.isPlaying)
    }

    /// 渐弱途中才开始投放:手机的音量先还回去,音箱从它自己现在的音量往下降,不会拿手机的满音量去算。
    func testCastingInTheMiddleOfTheFadeStartsFromTheSpeakersOwnVolume() async throws {
        let speaker = try FakeSpeaker(volume: 20), player = try makePlayer()
        let renderer = try await start(speaker)
        player.isPlaying = true
        player.scheduleSleep(until: Date().addingTimeInterval(8))
        cleanups.append { player.cancelSleep() }
        try await eventually("the phone is fading") { player.audioEngine.userVolume < 1 }
        cast(player, to: renderer)
        try await eventually("the speaker is fading") { speaker.volume < 20 }
        XCTAssertEqual(player.audioEngine.userVolume, 1)
        XCTAssertTrue(speaker.commands.allSatisfy { Int($0.dropFirst("volume ".count)).map { $0 < 20 } ?? false }, "\(speaker.commands)")
    }

    /// 播放页的音量条:投放时画的是音箱的音量。
    func testThePlayerPageShowsTheSpeakersVolumeWhileCasting() async throws {
        let speaker = try FakeSpeaker(volume: 25), player = try makePlayer()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let size = CGSize(width: 200, height: 60)
        let host = UIHostingController(rootView: PlayerOutputVolumeSlider(trackStyle: .system, fillTint: .red, fillGradient: [])
            .environment(player).environment(\.colorScheme, .light).frame(width: size.width, height: size.height).background(.white))
        host.safeAreaRegions = []
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = host
        window.isHidden = false
        cleanups.append {
            window.isHidden = true
            window.rootViewController = nil
        }
        /// 从左往右填了多少:填的那一段偏红(颜色是半透明的),底轨是灰的。
        func filled() -> Double {
            host.view.frame = CGRect(origin: .zero, size: size)
            host.view.layoutIfNeeded()
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
            }
            var pixels = [UInt8](repeating: 0, count: 200 * 60 * 4)
            guard let cgImage = image.cgImage, let context = CGContext(
                data: &pixels, width: 200, height: 60, bitsPerComponent: 8, bytesPerRow: 800,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return -1 }
            context.draw(cgImage, in: CGRect(origin: .zero, size: size))
            let red = (0..<200).filter { x in
                (0..<60).contains { y in
                    let at = (y * 200 + x) * 4
                    return Int(pixels[at]) - Int(pixels[at + 1]) > 50
                }
            }
            return Double(red.count) / 200
        }
        func waitUntilFilled(_ share: Double, line: UInt = #line) async throws {
            var last = -1.0
            for _ in 0..<60 {
                last = filled()
                if abs(last - share) < 0.06 { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTFail("filled \(last), expected \(share)", line: line)
        }
        cast(player, to: try await start(speaker))
        try await eventually("read the speaker's volume") { player.playbackVolume == 0.25 }
        try await waitUntilFilled(0.25)
        player.setPlaybackVolume(0.75)
        try await waitUntilFilled(0.75)
    }
}

/// 一台会报音量、改音量、播放和暂停的音箱,按先后记下收到的改动。
private final class FakeSpeaker: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "CastingVolumeTests.speaker")
    private let lock = NSLock()
    private let maximum: Int
    private var currentVolume: Int
    private var received: [String] = []

    var volume: Int {
        get { lock.withLock { currentVolume } }
        set { lock.withLock { currentVolume = newValue } }
    }
    var commands: [String] { lock.withLock { received } }

    init(volume: Int, maximum: Int = 100) throws {
        currentVolume = volume
        self.maximum = maximum
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            connection.start(queue: self.queue)
            self.receive(connection, Data())
        }
    }

    func start() async throws -> URL {
        listener.start(queue: queue)
        for _ in 0..<5_000 {
            if let port = listener.port, port.rawValue != 0 { return URL(string: "http://127.0.0.1:\(port.rawValue)/")! }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw URLError(.timedOut)
    }

    func stop() { listener.cancel() }

    private func receive(_ connection: NWConnection, _ buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self, error == nil else { return connection.cancel() }
            let request = String(decoding: buffered + (data ?? Data()), as: UTF8.self)
            let parts = request.components(separatedBy: "\r\n\r\n")
            let length = request.range(of: "content-length: ", options: .caseInsensitive)
                .flatMap { Int(request[$0.upperBound...].prefix { $0.isNumber }) } ?? 0
            guard parts.count > 1, parts.dropFirst().joined(separator: "\r\n\r\n").utf8.count >= length else {
                return complete ? connection.cancel() : self.receive(connection, buffered + (data ?? Data()))
            }
            let body = Data(self.answer(request).utf8)
            var payload = Data("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
            payload.append(body)
            connection.send(content: payload, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private func answer(_ request: String) -> String {
        if request.hasPrefix("GET /device.xml") {
            return "<root><device><serviceList><service><serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>"
                + "<SCPDURL>/rc.xml</SCPDURL></service></serviceList></device></root>"
        }
        if request.hasPrefix("GET /rc.xml") {
            return "<scpd><serviceStateTable><stateVariable sendEvents=\"no\"><name>Volume</name><allowedValueRange>"
                + "<minimum>0</minimum><maximum>\(maximum)</maximum></allowedValueRange></stateVariable></serviceStateTable></scpd>"
        }
        return lock.withLock {
            if request.contains("<u:GetVolume") { return "<CurrentVolume>\(currentVolume)</CurrentVolume>" }
            if request.contains("<u:SetVolume"), let value = DLNADIDLLiteBuilder.extractTag("DesiredVolume", from: request).flatMap({ Int($0) }) {
                currentVolume = value
                received.append("volume \(value)")
            } else if request.contains("<u:Pause") {
                received.append("pause")
            }
            return ""
        }
    }
}
