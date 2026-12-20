#if os(iOS)
import AVFoundation
import Foundation
import Observation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class AmbientSoundMixerTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUp() async throws {
        try await super.setUp()
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ambient-mixer-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
        temporaryDirectory = nil
        try await super.tearDown()
    }

    // MARK: Mixing real local files

    func testMixesSeveralLocalFilesLoopingWithIndependentVolumes() async throws {
        let files = [
            "rain": try writeToneWAV(named: "rain", frequency: 220, seconds: 0.2),
            "waves": try writeToneWAV(named: "waves", frequency: 330, seconds: 0.2)
        ]
        let created = FileVoiceBox()
        let mixer = AmbientSoundMixer(
            primary: nil,
            resolveLocalFile: { files[$0.id] },
            makeVoice: { url in
                let voice = try AmbientSoundFileVoice(url: url)
                created.voices.append(voice)
                return voice
            },
            activateSession: { true }
        )

        await mixer.add(Self.song("rain"))
        await mixer.add(Self.song("waves"))

        XCTAssertEqual(mixer.channels.map(\.songID), ["rain", "waves"])
        XCTAssertTrue(mixer.isPlaying)
        XCTAssertEqual(created.voices.count, 2)
        XCTAssertTrue(created.voices.allSatisfy { $0.isPlaying && $0.loopsIndefinitely })

        mixer.setVolume(0.25, for: "rain")
        mixer.setVolume(3, for: "waves")
        XCTAssertEqual(created.voices[0].volume, 0.25, accuracy: 0.001)
        XCTAssertEqual(created.voices[1].volume, 1, accuracy: 0.001)
        XCTAssertEqual(mixer.channels.map(\.volume), [0.25, 1])

        // Both files are 0.2 s long; they are still sounding well after that because they loop.
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertTrue(created.voices.allSatisfy(\.isPlaying))

        mixer.pause()
        XCTAssertFalse(mixer.isPlaying)
        XCTAssertTrue(created.voices.allSatisfy { !$0.isPlaying })
        mixer.resume()
        XCTAssertTrue(mixer.isPlaying)
        XCTAssertTrue(created.voices.allSatisfy(\.isPlaying))

        mixer.close()
        XCTAssertTrue(mixer.channels.isEmpty)
        XCTAssertFalse(mixer.isPlaying)
        XCTAssertTrue(created.voices.allSatisfy { !$0.isPlaying })
    }

    func testMissingOrUnreadableLocalFileIsUnavailableWithoutTouchingPrimaryPlayback() async throws {
        let unreadable = temporaryDirectory.appendingPathComponent("unreadable.wav")
        try Data("not audio".utf8).write(to: unreadable)
        let primary = FakePrimaryPlayback()
        primary.isPlaying = true
        let mixer = AmbientSoundMixer(
            primary: primary,
            resolveLocalFile: { $0.id == "unreadable" ? unreadable : nil },
            makeVoice: { try AmbientSoundFileVoice(url: $0) },
            activateSession: { true }
        )

        await mixer.add(Self.song("not-on-device"))
        XCTAssertEqual(mixer.lastUnavailableSongID, "not-on-device")
        await mixer.add(Self.song("unreadable"))

        XCTAssertEqual(mixer.lastUnavailableSongID, "unreadable")
        XCTAssertTrue(mixer.channels.isEmpty)
        XCTAssertFalse(mixer.isPlaying)
        XCTAssertTrue(mixer.canAddMore)
        XCTAssertEqual(primary.pauseCount, 0)
        XCTAssertTrue(primary.isPlaying)
        mixer.close()
    }

    // MARK: Primary player and session

    func testStartingMixPausesPrimaryAndPrimaryPlaybackPausesMix() async throws {
        let primary = FakePrimaryPlayback()
        primary.isPlaying = true
        let factory = FakeVoiceFactory()
        let mixer = makeMixer(primary: primary, factory: factory)

        await mixer.add(Self.song("rain"))
        XCTAssertEqual(primary.pauseCount, 1)
        XCTAssertFalse(primary.isPlaying)
        XCTAssertTrue(mixer.isPlaying)
        XCTAssertTrue(factory.made[0].isPlaying)

        primary.isPlaying = true
        try await waitUntil { !mixer.isPlaying }
        XCTAssertFalse(factory.made[0].isPlaying)
        XCTAssertEqual(mixer.channels.map(\.songID), ["rain"])

        mixer.resume()
        XCTAssertTrue(mixer.isPlaying)
        XCTAssertEqual(primary.pauseCount, 2)
        XCTAssertFalse(primary.isPlaying)

        // The observation re-arms after each change.
        primary.isPlaying = true
        try await waitUntil { !mixer.isPlaying }

        mixer.close()
        primary.isPlaying = false
        primary.isPlaying = true
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(primary.pauseCount, 2)
        XCTAssertFalse(mixer.isPlaying)
    }

    func testSessionActivationFailureKeepsMixSilentAndPrimaryUntouched() async {
        let primary = FakePrimaryPlayback()
        primary.isPlaying = true
        let factory = FakeVoiceFactory()
        let session = SessionStub()
        session.activates = false
        let mixer = makeMixer(primary: primary, factory: factory, session: session)

        await mixer.add(Self.song("rain"))
        XCTAssertEqual(mixer.channels.count, 1)
        XCTAssertFalse(mixer.isPlaying)
        XCTAssertFalse(factory.made[0].isPlaying)
        XCTAssertEqual(primary.pauseCount, 0)
        XCTAssertTrue(primary.isPlaying)

        session.activates = true
        primary.isPlaying = false
        primary.isLoading = true
        mixer.resume()
        XCTAssertTrue(mixer.isPlaying)
        XCTAssertEqual(primary.pauseCount, 1, "A primary item that is still loading is paused too")
        XCTAssertEqual(session.activationCount, 2)

        // Already sounding: adding another sound does not ask for the session again.
        await mixer.add(Self.song("fan"))
        XCTAssertEqual(session.activationCount, 2)
        XCTAssertTrue(factory.made.allSatisfy(\.isPlaying))
        mixer.close()
    }

    // MARK: Interruptions

    func testInterruptionPausesAndResumesOnlyWhenSystemAllows() async {
        let primary = FakePrimaryPlayback()
        let factory = FakeVoiceFactory()
        let mixer = makeMixer(primary: primary, factory: factory)
        await mixer.add(Self.song("rain"))
        await mixer.add(Self.song("fan"))
        XCTAssertTrue(mixer.isPlaying)

        mixer.handleInterruption(.began)
        XCTAssertFalse(mixer.isPlaying)
        XCTAssertTrue(factory.made.allSatisfy { !$0.isPlaying })

        // A sound added during the interruption stays silent.
        await mixer.add(Self.song("birds"))
        XCTAssertEqual(mixer.channels.count, 3)
        XCTAssertFalse(mixer.isPlaying)
        XCTAssertTrue(factory.made.allSatisfy { !$0.isPlaying })

        mixer.handleInterruption(.ended(shouldResume: false))
        XCTAssertFalse(mixer.isPlaying)

        mixer.resume()
        XCTAssertTrue(factory.made.allSatisfy(\.isPlaying))

        mixer.handleInterruption(.began)
        mixer.handleInterruption(.ended(shouldResume: true))
        XCTAssertTrue(mixer.isPlaying)
        XCTAssertTrue(factory.made.allSatisfy(\.isPlaying))

        // Paused before the interruption: the system's resume hint does not restart it.
        mixer.pause()
        mixer.handleInterruption(.began)
        mixer.handleInterruption(.ended(shouldResume: true))
        XCTAssertFalse(mixer.isPlaying)

        // Paused during the interruption.
        mixer.resume()
        mixer.handleInterruption(.began)
        mixer.pause()
        mixer.handleInterruption(.ended(shouldResume: true))
        XCTAssertFalse(mixer.isPlaying)

        // The primary player took over during the interruption.
        mixer.resume()
        mixer.handleInterruption(.began)
        primary.isPlaying = true
        mixer.handleInterruption(.ended(shouldResume: true))
        XCTAssertFalse(mixer.isPlaying)
        XCTAssertTrue(factory.made.allSatisfy { !$0.isPlaying })
        mixer.close()
    }

    func testInterruptionNotificationsAreParsed() {
        let typeKey = AVAudioSessionInterruptionTypeKey
        let optionKey = AVAudioSessionInterruptionOptionKey
        let began = Notification(
            name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [typeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        let resumable = Notification(
            name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [
                typeKey: AVAudioSession.InterruptionType.ended.rawValue,
                optionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
            ]
        )
        let endedWithoutResume = Notification(
            name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [typeKey: AVAudioSession.InterruptionType.ended.rawValue]
        )
        let unrelated = Notification(
            name: AVAudioSession.routeChangeNotification, object: nil,
            userInfo: [typeKey: AVAudioSession.InterruptionType.began.rawValue]
        )

        XCTAssertEqual(AmbientSoundMixerInterruption(began), .began)
        XCTAssertEqual(AmbientSoundMixerInterruption(resumable), .ended(shouldResume: true))
        XCTAssertEqual(AmbientSoundMixerInterruption(endedWithoutResume), .ended(shouldResume: false))
        XCTAssertNil(AmbientSoundMixerInterruption(unrelated))
    }

    // MARK: Bounds and lifecycle

    func testChannelLimitStopAndCloseReleaseEveryVoice() async {
        let factory = FakeVoiceFactory()
        let mixer = makeMixer(primary: nil, factory: factory)
        let limit = AmbientSoundMixer.maximumChannels

        for index in 0..<(limit + 2) {
            await mixer.add(Self.song("sound-\(index)"))
        }
        XCTAssertEqual(mixer.channels.count, limit)
        XCTAssertEqual(factory.made.count, limit)
        XCTAssertFalse(mixer.canAddMore)
        XCTAssertTrue(mixer.channels.allSatisfy { $0.volume == AmbientSoundMixer.defaultVolume })

        mixer.remove("sound-0")
        XCTAssertEqual(factory.made[0].stopCount, 1)
        XCTAssertTrue(mixer.canAddMore)
        XCTAssertTrue(mixer.isPlaying)

        mixer.stop()
        XCTAssertTrue(mixer.channels.isEmpty)
        XCTAssertFalse(mixer.isPlaying)
        XCTAssertTrue(factory.made.allSatisfy { $0.stopCount == 1 && !$0.isPlaying })

        // Still usable after stop.
        await mixer.add(Self.song("again"))
        XCTAssertEqual(mixer.channels.map(\.songID), ["again"])
        XCTAssertTrue(mixer.isPlaying)

        mixer.close()
        XCTAssertTrue(mixer.isClosed)
        XCTAssertTrue(mixer.channels.isEmpty)
        XCTAssertTrue(factory.made.allSatisfy { $0.stopCount == 1 && !$0.isPlaying })

        await mixer.add(Self.song("after-close"))
        mixer.resume()
        XCTAssertTrue(mixer.channels.isEmpty)
        XCTAssertFalse(mixer.isPlaying)
        XCTAssertEqual(factory.made.count, limit + 1)
    }

    func testRemovingOrClosingWhileResolvingDropsTheLateFile() async throws {
        let gate = ResolveGate()
        let factory = FakeVoiceFactory()
        let mixer = AmbientSoundMixer(
            primary: nil,
            resolveLocalFile: { song in
                await gate.wait()
                return Self.fakeURL(song.id)
            },
            makeVoice: { try factory.make($0) },
            activateSession: { true }
        )

        let removed = Task { await mixer.add(Self.song("rain")) }
        try await waitUntil { mixer.isPending("rain") }
        XCTAssertEqual(gate.waiting, 1)
        mixer.remove("rain")
        XCTAssertFalse(mixer.isPending("rain"))
        gate.open()
        await removed.value
        XCTAssertTrue(mixer.channels.isEmpty)
        XCTAssertTrue(factory.made.isEmpty)
        XCTAssertFalse(mixer.isPlaying)

        let closed = Task { await mixer.add(Self.song("fan")) }
        try await waitUntil { mixer.isPending("fan") }
        mixer.close()
        gate.open()
        await closed.value
        XCTAssertTrue(mixer.channels.isEmpty)
        XCTAssertTrue(factory.made.isEmpty)
    }

    func testClosedMixerReleasesItsVoicesAndItself() async {
        let released = WeakVoiceBox()
        let primary = FakePrimaryPlayback()
        var mixer: AmbientSoundMixer? = AmbientSoundMixer(
            primary: primary,
            resolveLocalFile: { Self.fakeURL($0.id) },
            makeVoice: { _ in
                let voice = FakeVoice()
                released.voice = voice
                return voice
            },
            activateSession: { true }
        )
        weak var weakMixer = mixer

        await mixer?.add(Self.song("rain"))
        XCTAssertNotNil(released.voice)
        mixer?.close()
        XCTAssertNil(released.voice)
        mixer = nil
        XCTAssertNil(weakMixer)
    }

    // MARK: Helpers

    private func makeMixer(
        primary: FakePrimaryPlayback?,
        factory: FakeVoiceFactory,
        session: SessionStub = SessionStub()
    ) -> AmbientSoundMixer {
        AmbientSoundMixer(
            primary: primary,
            resolveLocalFile: { Self.fakeURL($0.id) },
            makeVoice: { try factory.make($0) },
            activateSession: { session.activate() }
        )
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        _ condition: () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    private static func song(_ id: String) -> Song {
        Song(
            id: id, title: "Sound \(id)", duration: 1, fileFormat: .wav,
            filePath: "/Ambient/\(id).wav", sourceID: "local-fixture"
        )
    }

    private static func fakeURL(_ id: String) -> URL {
        URL(fileURLWithPath: "/Ambient/\(id).wav")
    }

    private func writeToneWAV(named name: String, frequency: Double, seconds: Double) throws -> URL {
        let sampleRate = 44_100.0
        let frameCount = Int(sampleRate * seconds)
        let url = temporaryDirectory.appendingPathComponent("\(name).wav")
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false
        ))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)))
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for index in 0..<frameCount {
            let sample = Float(sin(2 * Double.pi * frequency * Double(index) / sampleRate) * 0.3)
            channels[0][index] = sample
            channels[1][index] = sample
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }
}

@MainActor
private final class FakeVoice: AmbientSoundMixerVoice {
    var volume: Float = 1
    private(set) var isPlaying = false
    private(set) var stopCount = 0

    func play() -> Bool {
        isPlaying = true
        return true
    }

    func pause() {
        isPlaying = false
    }

    func stop() {
        isPlaying = false
        stopCount += 1
    }
}

@MainActor
private final class FakeVoiceFactory {
    private(set) var made: [FakeVoice] = []

    func make(_ url: URL) throws -> any AmbientSoundMixerVoice {
        let voice = FakeVoice()
        made.append(voice)
        return voice
    }
}

@MainActor
@Observable
private final class FakePrimaryPlayback {
    var isPlaying = false
    var isLoading = false
    var pauseCount = 0
}

extension FakePrimaryPlayback: AmbientSoundMixerPrimaryPlayback {
    func pauseForAmbientMixer() {
        pauseCount += 1
        isPlaying = false
        isLoading = false
    }
}

@MainActor
private final class SessionStub {
    var activates = true
    private(set) var activationCount = 0

    func activate() -> Bool {
        activationCount += 1
        return activates
    }
}

@MainActor
private final class FileVoiceBox {
    var voices: [AmbientSoundFileVoice] = []
}

@MainActor
private final class WeakVoiceBox {
    weak var voice: FakeVoice?
}

@MainActor
private final class ResolveGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var waiting: Int { waiters.count }

    func wait() async {
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        let resumed = waiters
        waiters.removeAll()
        for waiter in resumed {
            waiter.resume()
        }
    }
}
#endif
