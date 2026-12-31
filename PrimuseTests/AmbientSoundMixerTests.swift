#if os(iOS)
import AVFoundation
import Foundation
import Observation
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

@MainActor
@Observable
private final class AmbientGridPlayback {
    var songID = ""
}

@MainActor
final class AmbientSoundGridTests: XCTestCase {
    func testScrollingPastThePlayingRowDoesNotJumpToThePreviousGroup() async throws {
        let groups = [11, 39, 38, 8].enumerated().map { index, count in
            AmbientSoundGroup(id: "\(index)", title: "Group \(index)", songIDs: (0..<count).map { "\(index)-\($0)" })
        }
        let playback = AmbientGridPlayback()
        let content = ScrollViewReader { _ in
            let current = playback.songID
            ScrollView {
                VStack(spacing: 20) {
                    Color.clear.frame(height: 140)
                    AmbientSoundGrid(groups: groups) { group in
                        Text(verbatim: group.id).frame(height: 24)
                    } card: { _, id in
                        Color.blue.aspectRatio(1, contentMode: .fit)
                            .overlay { if current == id { Circle().stroke() } }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 440, height: 956)
        defer { window.isHidden = true }
        let host = UIHostingController(rootView: content)
        window.rootViewController = host
        window.isHidden = false
        host.view.layoutIfNeeded()
        func findScroll(_ view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView { return scroll }
            return view.subviews.lazy.compactMap { findScroll($0) }.first
        }
        let scroll = try XCTUnwrap(findScroll(host.view))
        try await Task.sleep(for: .milliseconds(60))
        // 440 点宽时每行两张 197 点的卡片，行距 14 点。前两组共 26 行。
        let rowStride: CGFloat = 211
        for row in 0..<43 {
            if (26...33).contains(row) {
                playback.songID = groups[2].songIDs[(row - 25) * 2 + 1]
                try await Task.sleep(for: .milliseconds(20))
            }
            let target = CGFloat(row) * rowStride
            scroll.setContentOffset(CGPoint(x: 0, y: target), animated: false)
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
            if scroll.contentOffset.y < target - rowStride {
                XCTFail("Scrolled to \(target), jumped back to \(scroll.contentOffset.y)")
                return
            }
        }
    }
}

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

    // MARK: App-owned mix (#636)

    /// The mixer belongs to the app now: dismissing its page only clears the stale "can't play" mark.
    func testClosingTheMixerPageKeepsTheMixPlaying() async throws {
        let factory = FakeVoiceFactory()
        let mixer = AmbientSoundMixer(
            primary: nil,
            resolveLocalFile: { $0.id == "not-on-device" ? nil : Self.fakeURL($0.id) },
            makeVoice: { try factory.make($0) },
            activateSession: { true }
        )
        await mixer.add(Self.song("rain"))
        await mixer.add(Self.song("not-on-device"))
        XCTAssertTrue(mixer.isPlaying)
        XCTAssertEqual(mixer.lastUnavailableSongID, "not-on-device")

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        try await waitUntil { root.viewIfLoaded?.window != nil }
        let page = UIHostingController(rootView: AmbientSoundMixerView(mixer: mixer, songs: []))
        root.present(page, animated: false)
        // Dismiss only after the presentation has finished; a dismissal during it is ignored.
        try await waitUntil {
            root.presentedViewController === page && !page.isBeingPresented
                && page.transitionCoordinator == nil && page.viewIfLoaded?.window != nil
        }
        root.dismiss(animated: false)
        try await waitUntil { root.presentedViewController == nil && mixer.lastUnavailableSongID == nil }

        XCTAssertFalse(mixer.isClosed)
        XCTAssertTrue(mixer.isPlaying)
        XCTAssertEqual(mixer.channels.map(\.songID), ["rain"])
        XCTAssertTrue(factory.made[0].isPlaying)
        XCTAssertEqual(factory.made[0].stopCount, 0)

        mixer.stop()
        XCTAssertFalse(mixer.isPlaying)
        XCTAssertTrue(mixer.channels.isEmpty)
        XCTAssertEqual(factory.made[0].stopCount, 1)
        mixer.close()
    }

    func testPlayingASavedMixSkipsWhatIsGoneAndKeepsTheSavedLevels() async throws {
        let primary = FakePrimaryPlayback()
        let factory = FakeVoiceFactory()
        let mixer = AmbientSoundMixer(
            primary: primary,
            resolveLocalFile: { $0.id == "evicted" ? nil : Self.fakeURL($0.id) },
            makeVoice: { try factory.make($0) },
            activateSession: { true }
        )
        await mixer.add(Self.song("fan"))
        primary.isPlaying = true
        try await waitUntil { !mixer.isPlaying }

        let mix = AmbientSoundMix(id: "rainy-night", name: "Rainy Night", tracks: [
            AmbientSoundMix.Track(songID: "rain", volume: 0.3),
            AmbientSoundMix.Track(songID: "removed-from-library", volume: 0.9),
            AmbientSoundMix.Track(songID: "evicted", volume: 0.5),
            AmbientSoundMix.Track(songID: "waves", volume: 0.8),
        ])
        // The library lookup returns what it still has, in its own order.
        let result = await mixer.play(mix, songs: [Self.song("waves"), Self.song("evicted"), Self.song("rain")])

        XCTAssertEqual(result, .played(skippedCount: 2))
        XCTAssertEqual(mixer.channels.map(\.songID), ["rain", "waves"], "Saved order")
        XCTAssertEqual(mixer.channels.map(\.volume), [0.3, 0.8])
        XCTAssertEqual(mixer.loadedMixID, "rainy-night")
        XCTAssertNil(mixer.loadingMixID)
        XCTAssertTrue(mixer.isPlaying)
        XCTAssertFalse(primary.isPlaying, "Still mutually exclusive with the primary player")
        XCTAssertEqual(factory.made.count, 3)
        XCTAssertEqual(factory.made[0].stopCount, 1, "The previous mix is released")
        XCTAssertEqual(factory.made[1].volume, 0.3, accuracy: 0.001)
        XCTAssertEqual(factory.made[2].volume, 0.8, accuracy: 0.001)
        XCTAssertTrue(factory.made[1].isPlaying && factory.made[2].isPlaying)

        // Saving the edited mix as a new one makes that the mix it came from; emptying it forgets it.
        mixer.adoptSavedMix(id: "rainy-night-2")
        XCTAssertEqual(mixer.loadedMixID, "rainy-night-2")
        mixer.remove("rain")
        XCTAssertEqual(mixer.loadedMixID, "rainy-night-2")
        mixer.remove("waves")
        XCTAssertNil(mixer.loadedMixID)
        XCTAssertFalse(mixer.isPlaying)
        mixer.close()
    }

    func testSavedMixWithNothingPlayableLeavesTheCurrentMixAlone() async {
        let factory = FakeVoiceFactory()
        let mixer = AmbientSoundMixer(
            primary: nil,
            resolveLocalFile: { $0.id == "evicted" ? nil : Self.fakeURL($0.id) },
            makeVoice: { try factory.make($0) },
            activateSession: { true }
        )
        await mixer.add(Self.song("fan"))
        let mix = AmbientSoundMix(id: "gone", name: "Gone", tracks: [
            AmbientSoundMix.Track(songID: "removed-from-library", volume: 0.5),
            AmbientSoundMix.Track(songID: "evicted", volume: 0.5),
        ])

        let result = await mixer.play(mix, songs: [Self.song("evicted")])

        XCTAssertEqual(result, .noneAvailable)
        XCTAssertEqual(mixer.channels.map(\.songID), ["fan"])
        XCTAssertTrue(mixer.isPlaying)
        XCTAssertEqual(factory.made.count, 1)
        XCTAssertEqual(factory.made[0].stopCount, 0)
        XCTAssertNil(mixer.loadedMixID)
        XCTAssertNil(mixer.loadingMixID)
        mixer.close()
    }

    func testStoppingWhileASavedMixLoadsCancelsIt() async throws {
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
        let mix = AmbientSoundMix(id: "night", name: "Night", tracks: [AmbientSoundMix.Track(songID: "rain", volume: 0.4)])

        let loading = Task { await mixer.play(mix, songs: [Self.song("rain")]) }
        try await waitUntil { mixer.loadingMixID == "night" && gate.waiting == 1 }
        mixer.stop()
        XCTAssertNil(mixer.loadingMixID)
        gate.open()
        let result = await loading.value

        XCTAssertEqual(result, .cancelled)
        XCTAssertTrue(mixer.channels.isEmpty)
        XCTAssertTrue(factory.made.isEmpty)
        XCTAssertFalse(mixer.isPlaying)
        XCTAssertNil(mixer.loadedMixID)
        mixer.close()
    }

    // MARK: Sleep timer

    func testSleepTimerFadesThenPausesTheMixWithoutClearingIt() async {
        let primary = FakePrimaryPlayback()
        let factory = FakeVoiceFactory()
        let mixer = makeMixer(primary: primary, factory: factory)
        await mixer.add(Self.song("rain"))
        mixer.setVolume(0.8, for: "rain")

        postSleepTimerFade(0.5, from: primary)
        XCTAssertEqual(factory.made[0].volume, 0.4, accuracy: 0.001)
        XCTAssertEqual(mixer.channels[0].volume, 0.8, accuracy: 0.001, "The fade leaves the mix's own levels alone")
        mixer.setVolume(0.6, for: "rain")
        XCTAssertEqual(factory.made[0].volume, 0.3, accuracy: 0.001)

        // Cancelled or extended during the fade: back to full level, still playing.
        postSleepTimerFade(1, from: primary)
        XCTAssertEqual(factory.made[0].volume, 0.6, accuracy: 0.001)
        XCTAssertTrue(mixer.isPlaying)

        // Another player's timer is not this mixer's timer.
        let otherPlayer = FakePrimaryPlayback()
        postSleepTimerFade(0, from: otherPlayer)
        postSleepTimerRanOut(from: otherPlayer)
        XCTAssertTrue(mixer.isPlaying)
        XCTAssertEqual(factory.made[0].volume, 0.6, accuracy: 0.001)

        postSleepTimerFade(0.1, from: primary)
        postSleepTimerRanOut(from: primary)
        XCTAssertFalse(mixer.isPlaying)
        XCTAssertFalse(factory.made[0].isPlaying)
        XCTAssertEqual(mixer.channels.map(\.songID), ["rain"], "Paused, not cleared: one tap brings it back")
        XCTAssertEqual(factory.made[0].volume, 0.6, accuracy: 0.001, "Back at its own level for the next resume")

        // Stopped by the timer: the end of an interruption does not restart it.
        mixer.handleInterruption(.began)
        mixer.handleInterruption(.ended(shouldResume: true))
        XCTAssertFalse(mixer.isPlaying)

        mixer.resume()
        XCTAssertTrue(mixer.isPlaying)
        XCTAssertEqual(factory.made[0].volume, 0.6, accuracy: 0.001)
        mixer.close()
    }

    /// End to end with the real player: its sleep countdown (the Ambient page's quick timer and the regular
    /// sleep timer both schedule it) fades the mix and pauses it when the time is up.
    func testPlayerSleepTimerPausesTheMix() async throws {
        let suite = "ambient-mixer-sleep-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let player = AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: temporaryDirectory.appendingPathComponent("session.json"))
        )
        defer {
            player.cancelSleep()
            player.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let factory = FakeVoiceFactory()
        let mixer = AmbientSoundMixer(
            primary: player,
            resolveLocalFile: { Self.fakeURL($0.id) },
            makeVoice: { try factory.make($0) },
            activateSession: { true }
        )
        await mixer.add(Self.song("rain"))
        XCTAssertTrue(mixer.isPlaying)

        player.scheduleSleep(until: Date().addingTimeInterval(1))
        try await waitUntil(timeout: .seconds(6)) { !mixer.isPlaying }

        XCTAssertNil(player.sleepTimerEndDate)
        XCTAssertEqual(mixer.channels.map(\.songID), ["rain"])
        XCTAssertFalse(factory.made[0].isPlaying)
        XCTAssertEqual(factory.made[0].volume, AmbientSoundMixer.defaultVolume, accuracy: 0.001)
        mixer.close()
    }

    // MARK: Helpers

    private func postSleepTimerFade(_ level: Float, from player: AnyObject) {
        NotificationCenter.default.post(
            name: SleepTimerSignal.fade,
            object: player,
            userInfo: [SleepTimerSignal.levelKey: level]
        )
    }

    private func postSleepTimerRanOut(from player: AnyObject) {
        NotificationCenter.default.post(name: SleepTimerSignal.ranOut, object: player)
    }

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
final class AmbientSoundMixStoreTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        for suite in suites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        suites.removeAll()
        super.tearDown()
    }

    func testSavedMixesSurviveRelaunchAndEdits() throws {
        let defaults = try makeDefaults()
        let store = AmbientSoundMixStore(defaults: defaults)
        XCTAssertTrue(store.mixes.isEmpty)

        let night = try XCTUnwrap(store.save(
            named: "  Rainy   Night ",
            channels: [Self.channel("rain", 0.3), Self.channel("fan", 0.7)]
        ))
        XCTAssertEqual(night.name, "Rainy Night")
        XCTAssertEqual(night.tracks, [Self.track("rain", 0.3), Self.track("fan", 0.7)])
        XCTAssertNil(store.save(named: "   ", channels: [Self.channel("rain", 0.3)]))
        XCTAssertNil(store.save(named: "Nothing", channels: []))
        let harbor = try XCTUnwrap(store.save(named: "Harbor", channels: [Self.channel("waves", 0.5)]))
        XCTAssertEqual(store.suggestedName, String(format: String(localized: "ambient_mix_default_name_format"), 3))

        XCTAssertEqual(AmbientSoundMixStore(defaults: defaults).mixes, store.mixes, "Saved mixes are back after a relaunch")

        XCTAssertTrue(store.isUnchanged(night, channels: [Self.channel("rain", 0.3), Self.channel("fan", 0.7)]))
        XCTAssertFalse(store.isUnchanged(night, channels: [Self.channel("rain", 0.5), Self.channel("fan", 0.7)]))
        XCTAssertTrue(store.update(id: night.id, channels: [Self.channel("fan", 0.2)]))
        XCTAssertTrue(store.rename(id: harbor.id, to: "Quiet Harbor"))
        XCTAssertFalse(store.rename(id: harbor.id, to: " "))
        XCTAssertFalse(store.update(id: "missing", channels: [Self.channel("fan", 0.2)]))

        let relaunched = AmbientSoundMixStore(defaults: defaults)
        XCTAssertEqual(relaunched.mix(id: night.id)?.name, "Rainy Night")
        XCTAssertEqual(relaunched.mix(id: night.id)?.tracks, [Self.track("fan", 0.2)])
        XCTAssertEqual(relaunched.mix(id: harbor.id)?.name, "Quiet Harbor")
        XCTAssertNil(relaunched.mix(id: nil))

        store.delete(id: night.id)
        XCTAssertEqual(AmbientSoundMixStore(defaults: defaults).mixes.map(\.id), [harbor.id])
        store.delete(id: harbor.id)
        XCTAssertTrue(store.mixes.isEmpty)
        XCTAssertNil(defaults.object(forKey: AmbientSoundMixLibrary.storageKey), "Nothing saved, nothing stored")
    }

    /// Saved mixes follow the equalizer presets: kept on this device and carried by the settings backup file.
    func testSavedMixesTravelWithTheOfflineSettingsBackup() throws {
        XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(AmbientSoundMixLibrary.storageKey))
        XCTAssertTrue(OfflineSettingsCatalog.jsonKeys.contains(AmbientSoundMixLibrary.storageKey))

        let source = try makeDefaults()
        let store = AmbientSoundMixStore(defaults: source)
        store.save(named: "Forest Walk", channels: [Self.channel("birds", 0.4), Self.channel("stream", 0.9)])
        store.save(named: "Harbor", channels: [Self.channel("waves", 1)])
        let backup = try OfflineSettingsBackup.decode(
            OfflineSettingsBackupService.snapshot(defaults: source, sharedDefaults: nil).encoded()
        )
        XCTAssertNotNil(backup.standard.values[AmbientSoundMixLibrary.storageKey])

        let target = try makeDefaults()
        let restored = AmbientSoundMixStore(defaults: target)
        XCTAssertTrue(restored.mixes.isEmpty)
        try OfflineSettingsBackupService.restorePreferences(
            backup,
            defaults: target,
            cloud: CloudKVSSync(store: nil, defaults: target, observing: nil),
            sharedDefaults: nil
        )
        restored.reloadAfterOfflineImport()
        XCTAssertEqual(restored.mixes, store.mixes)
    }

    // MARK: Helpers

    private func makeDefaults() throws -> UserDefaults {
        let suite = "AmbientSoundMixStoreTests-\(UUID().uuidString)"
        suites.append(suite)
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private static func channel(_ songID: String, _ volume: Float) -> AmbientSoundMixerChannel {
        AmbientSoundMixerChannel(songID: songID, title: "Sound \(songID)", volume: volume)
    }

    private static func track(_ songID: String, _ volume: Float) -> AmbientSoundMix.Track {
        AmbientSoundMix.Track(songID: songID, volume: volume)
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
