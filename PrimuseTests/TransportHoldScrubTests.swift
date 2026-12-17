import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class TransportHoldScrubTests: XCTestCase {
    private func makePlayer() throws -> (AudioPlayerService, UserDefaults) {
        let name = "HoldSeek.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        let player = AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            activateAudioSession: { _ in XCTFail("Preview and paused seeks must not start playback") }
        )
        player.currentSong = Song(id: "harbor", title: "Harbor", duration: 180, fileFormat: .mp3,
                                  filePath: "/Harbor.mp3", sourceID: "music")
        player.duration = 180
        player.currentTime = 30
        return (player, defaults)
    }

    func testDefaultPreviewAndReleaseAgreeWithoutChangingPlaybackDuringHold() throws {
        let (player, defaults) = try makePlayer()
        let scrub = TransportHoldScrub(defaults: defaults)
        let owner = UUID()
        scrub.begin(owner: owner, forward: true, player: player, now: 10)
        let session = try XCTUnwrap(scrub.session)
        XCTAssertEqual(session.position(at: 11), 33)
        XCTAssertEqual(session.position(at: 15.5), 46.5)
        XCTAssertEqual(player.currentTime, 30)
        scrub.finish(owner: owner, player: player, cancelled: false, now: 15.5)
        XCTAssertNil(scrub.session)
        XCTAssertEqual(player.currentTime, 46.5)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(scrub.consumesTap(forward: false, now: 15.51))
        XCTAssertTrue(scrub.consumesTap(forward: true, now: 15.51))
        XCTAssertFalse(scrub.consumesTap(forward: true, now: 15.52))
        scrub.finish(owner: owner, player: player, cancelled: false, now: 16)
        XCTAssertEqual(player.currentTime, 46.5)
    }

    func testFasterPreferenceRampsContinuouslyAndShortClipsStaySlower() throws {
        let (player, defaults) = try makePlayer()
        defaults.set(true, forKey: MusicHoldSeek.acceleratesKey)
        let scrub = TransportHoldScrub(defaults: defaults)
        scrub.begin(owner: UUID(), forward: true, player: player, now: 0)
        let motion = try XCTUnwrap(scrub.session?.motion)
        XCTAssertEqual(motion.position(after: 4), 60, accuracy: 0.001)
        XCTAssertEqual(motion.position(after: 5), 72, accuracy: 0.001)
        var last = motion.start
        for frame in 1...360 {
            let next = motion.position(after: Double(frame) / 60)
            XCTAssertGreaterThan(next, last)
            XCTAssertLessThanOrEqual(next - last, 0.201)
            last = next
        }
        let clip = MusicHoldSeek(start: 0, range: 0...30, forward: true, accelerates: true)
        XCTAssertEqual(clip.position(after: 5), 9)
        let long = MusicHoldSeek(start: 0, range: 0...3600, forward: true, accelerates: true)
        XCTAssertEqual(long.position(after: 8) - long.position(after: 7), 30)
        XCTAssertTrue(SettingsCatalog.search("快退").contains { $0.id == "playback.musicHoldSeek" })
    }

    func testPlaybackRangeAndLastSecondDoNotJumpAcrossBoundaries() {
        let back = MusicHoldSeek(start: 27, range: 24...80, forward: false, accelerates: false)
        XCTAssertEqual(back.position(after: 10), 24)
        let forward = MusicHoldSeek(start: 27, range: 24...80, forward: true, accelerates: true)
        XCTAssertEqual(forward.position(after: 60), 79)
        let tail = MusicHoldSeek(start: 79.8, range: 24...80, forward: true, accelerates: false)
        XCTAssertEqual(tail.position(after: 2), 79.8)
    }

    func testCancellationAndTrackChangesDiscardPreviewAndDoNotSwallowNextTap() throws {
        let (player, defaults) = try makePlayer()
        let scrub = TransportHoldScrub(defaults: defaults)
        let owner = UUID()
        scrub.begin(owner: owner, forward: false, player: player, now: 10)
        XCTAssertTrue(scrub.consumesTap(forward: false, now: 11))
        scrub.finish(owner: owner, player: player, cancelled: true, now: 11)
        XCTAssertFalse(scrub.consumesTap(forward: false, now: 11.01))
        XCTAssertEqual(player.currentTime, 30)
        scrub.begin(owner: owner, forward: true, player: player, now: 12)
        player.playID = UUID()
        scrub.finish(owner: owner, player: player, cancelled: false, now: 17)
        XCTAssertEqual(player.currentTime, 30)
    }

    func testUnseekableDownloadDoesNotPreviewOrAccidentallySkip() throws {
        let (player, defaults) = try makePlayer()
        player.activeDecoderKind = .streaming
        let scrub = TransportHoldScrub(defaults: defaults)
        let owner = UUID()
        scrub.begin(owner: owner, forward: true, player: player, now: 2)
        XCTAssertNil(scrub.session)
        scrub.finish(owner: owner, player: player, cancelled: false, now: 5)
        XCTAssertTrue(scrub.consumesTap(forward: true, now: 5))
        XCTAssertEqual(player.currentTime, 30)
    }
}
