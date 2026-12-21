import XCTest
@testable import PrimuseKit

@MainActor
final class PlaylistResumeTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_000_000)

    /// 每个用例一份自己的 UserDefaults，用完清掉。
    private func withDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
        let suiteName = "PlaylistResumeTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        try body(defaults)
    }

    // MARK: - 继续播放从第几秒开始

    func testStartPositionSkipsTheFirstSecondsAndTheTail() {
        func start(_ position: Double, _ duration: Double) -> Double {
            PlaylistResumePolicy.startPosition(PlaylistResumePoint(
                playlistID: "p", songID: "s", position: position, duration: duration))
        }
        XCTAssertEqual(start(0, 200), 0)
        XCTAssertEqual(start(9.9, 200), 0)
        XCTAssertEqual(start(10, 200), 10)
        XCTAssertEqual(start(133, 200), 133)
        XCTAssertEqual(start(190, 200), 190)
        XCTAssertEqual(start(190.5, 200), 0, "离结尾不到 10 秒时从这首的开头放")
        XCTAssertEqual(start(500, 0), 500, "不知道时长时照记下的秒数")
        XCTAssertEqual(start(.nan, 200), 0)
    }

    // MARK: - 打开歌单时的提议

    func testOfferFindsTheFirstOccurrenceAndPromptsUnlessThePlayerSitsOnIt() {
        let point = PlaylistResumePoint(playlistID: "p", songID: "b", position: 61, duration: 240)
        let offer = PlaylistResumePolicy.offer(point: point, songIDs: ["a", "b", "c", "b"], currentSongID: "z")
        XCTAssertEqual(offer, .init(songID: "b", index: 1, position: 61, prompts: true))

        let sitting = PlaylistResumePolicy.offer(point: point, songIDs: ["a", "b"], currentSongID: "b")
        XCTAssertEqual(sitting?.index, 1)
        XCTAssertEqual(sitting?.prompts, false, "播放器正停在这一首：只定位，不再问")
    }

    func testNoOfferWithoutAPlaceToComeBackTo() {
        XCTAssertNil(PlaylistResumePolicy.offer(point: nil, songIDs: ["a"], currentSongID: nil))
        let gone = PlaylistResumePoint(playlistID: "p", songID: "x", position: 80, duration: 200)
        XCTAssertNil(PlaylistResumePolicy.offer(point: gone, songIDs: ["a", "b"], currentSongID: nil),
                     "那首已经不在这张歌单里")
        let opening = PlaylistResumePoint(playlistID: "p", songID: "a", position: 4, duration: 200)
        XCTAssertNil(PlaylistResumePolicy.offer(point: opening, songIDs: ["a", "b"], currentSongID: nil),
                     "刚从第一首的开头放起，没什么可接着听的")
        let firstSongMidway = PlaylistResumePoint(playlistID: "p", songID: "a", position: 95, duration: 200)
        XCTAssertEqual(PlaylistResumePolicy.offer(point: firstSongMidway, songIDs: ["a", "b"], currentSongID: nil)?.position, 95)
    }

    // MARK: - 存取

    func testLedgerKeepsTheNewestPointsWithinCapacityAcrossLaunches() {
        withDefaults { defaults in
            let ledger = PlaylistResumeLedger(defaults: defaults)
            for index in 0..<(PlaylistResumePolicy.capacity + 5) {
                ledger.save(PlaylistResumePoint(playlistID: "p\(index)", songID: "s", position: 20,
                                                updatedAt: base.addingTimeInterval(Double(index))))
            }
            let reopened = PlaylistResumeLedger(defaults: defaults)
            XCTAssertNil(reopened.point(for: "p0"))
            XCTAssertNil(reopened.point(for: "p4"))
            XCTAssertEqual(reopened.point(for: "p5")?.songID, "s")
            XCTAssertEqual(reopened.recent(limit: 2).map(\.playlistID),
                           ["p\(PlaylistResumePolicy.capacity + 4)", "p\(PlaylistResumePolicy.capacity + 3)"])
            reopened.remove(playlistID: "p5")
            XCTAssertNil(PlaylistResumeLedger(defaults: defaults).point(for: "p5"))
        }
    }

    func testRevisionMovesOnlyWhenTheSongChanges() {
        withDefaults { defaults in
            let ledger = PlaylistResumeLedger(defaults: defaults)
            ledger.save(PlaylistResumePoint(playlistID: "p", songID: "a", position: 0, updatedAt: base))
            let afterFirst = ledger.revision
            ledger.save(PlaylistResumePoint(playlistID: "p", songID: "a", position: 30, updatedAt: base.addingTimeInterval(15)))
            XCTAssertEqual(ledger.revision, afterFirst, "只改秒数不让页面重画")
            ledger.save(PlaylistResumePoint(playlistID: "p", songID: "b", position: 0, updatedAt: base.addingTimeInterval(20)))
            XCTAssertNotEqual(ledger.revision, afterFirst)
            XCTAssertEqual(ledger.point(for: "p")?.position, 0)
        }
    }

    // MARK: - 播放器这边

    func testRecorderFollowsThePlaylistAndIgnoresSongsQueuedFromElsewhere() {
        withDefaults { defaults in
            let ledger = PlaylistResumeLedger(defaults: defaults)
            let recorder = PlaylistResumeRecorder(ledger: ledger)
            recorder.begin(playlistID: "p")
            recorder.songChanged(to: "a", isMember: true, duration: 200, now: base)
            XCTAssertEqual(ledger.point(for: "p"), PlaylistResumePoint(playlistID: "p", songID: "a", position: 0,
                                                                         duration: 200, updatedAt: base))
            recorder.progress(songID: "a", position: 5, duration: 200, force: false, now: base.addingTimeInterval(5))
            XCTAssertEqual(ledger.point(for: "p")?.position, 0, "没到写的时候")
            recorder.progress(songID: "a", position: 16, duration: 200, force: false, now: base.addingTimeInterval(16))
            XCTAssertEqual(ledger.point(for: "p")?.position, 16)
            recorder.progress(songID: "a", position: 18, duration: 200, force: true, now: base.addingTimeInterval(18))
            XCTAssertEqual(ledger.point(for: "p")?.position, 18, "暂停时立刻写")

            recorder.songChanged(to: "elsewhere", isMember: false, now: base.addingTimeInterval(30))
            recorder.progress(songID: "elsewhere", position: 40, duration: 100, force: true, now: base.addingTimeInterval(70))
            XCTAssertEqual(ledger.point(for: "p")?.songID, "a", "排进来的别处的歌不覆盖原来的位置")
            XCTAssertEqual(ledger.point(for: "p")?.position, 18)

            recorder.songChanged(to: "b", isMember: true, now: base.addingTimeInterval(80))
            XCTAssertEqual(ledger.point(for: "p")?.songID, "b")

            recorder.begin(playlistID: nil)
            recorder.songChanged(to: "album-song", isMember: true, now: base.addingTimeInterval(90))
            XCTAssertFalse(recorder.isRecording)
            XCTAssertEqual(ledger.point(for: "p")?.songID, "b", "换去放专辑以后不再记这张歌单")
        }
    }

    func testFinishingThePlaylistForgetsIt() {
        withDefaults { defaults in
            let ledger = PlaylistResumeLedger(defaults: defaults)
            let recorder = PlaylistResumeRecorder(ledger: ledger)
            recorder.begin(playlistID: "p")
            recorder.songChanged(to: "last", isMember: true, now: base)
            recorder.finished()
            XCTAssertNil(ledger.point(for: "p"))
        }
    }

    func testResumeJumpsIntoTheSongWithoutLosingThePositionBeforeTheSeekLands() {
        withDefaults { defaults in
            let ledger = PlaylistResumeLedger(defaults: defaults)
            let recorder = PlaylistResumeRecorder(ledger: ledger)
            recorder.arm(playlistID: "p", songID: "b", position: 133)
            recorder.begin(playlistID: "p")
            recorder.songChanged(to: "b", isMember: true, duration: 240, now: base)
            XCTAssertEqual(ledger.point(for: "p")?.position, 133)
            recorder.progress(songID: "b", position: 0.4, duration: 240, force: true, now: base.addingTimeInterval(1))
            XCTAssertEqual(ledger.point(for: "p")?.position, 133, "跳过去之前的开头几秒不写")
            XCTAssertEqual(recorder.takeStartPosition(for: "b"), 133)
            XCTAssertNil(recorder.takeStartPosition(for: "b"), "用过即清")
            recorder.progress(songID: "b", position: 134, duration: 240, force: true, now: base.addingTimeInterval(2))
            XCTAssertEqual(ledger.point(for: "p")?.position, 134)
        }
    }

    func testTheProtectionBeforeTheSeekEndsExactlyTenSecondsLater() {
        withDefaults { defaults in
            let ledger = PlaylistResumeLedger(defaults: defaults)
            let recorder = PlaylistResumeRecorder(ledger: ledger)
            recorder.arm(playlistID: "p", songID: "b", position: 133)
            recorder.begin(playlistID: "p")
            recorder.songChanged(to: "b", isMember: true, duration: 240, now: base)
            recorder.progress(songID: "b", position: 1, duration: 240, force: true, now: base.addingTimeInterval(9.999))
            XCTAssertEqual(ledger.point(for: "p")?.position, 133, "差一点到十秒仍挡着")
            recorder.progress(songID: "b", position: 1, duration: 240, force: true, now: base.addingTimeInterval(10))
            XCTAssertEqual(ledger.point(for: "p")?.position, 1, "到十秒整就不再挡（含边界）")
        }
    }

    func testLedgerKeepsTheNewerCopyWhenTheStoreHoldsTwoForOnePlaylist() throws {
        try withDefaults { defaults in
            let older = PlaylistResumePoint(playlistID: "p", songID: "old", updatedAt: base)
            let newer = PlaylistResumePoint(playlistID: "p", songID: "new", updatedAt: base.addingTimeInterval(1))
            let same = PlaylistResumePoint(playlistID: "p", songID: "same-time", updatedAt: base.addingTimeInterval(1))
            defaults.set(try JSONEncoder().encode([older, newer, same]), forKey: PlaylistResumeLedger.storageKey)
            XCTAssertEqual(PlaylistResumeLedger(defaults: defaults).point(for: "p")?.songID, "new",
                           "同一时刻的两份留先读到的那份")
            defaults.set(try JSONEncoder().encode([newer, older]), forKey: PlaylistResumeLedger.storageKey)
            XCTAssertEqual(PlaylistResumeLedger(defaults: defaults).point(for: "p")?.songID, "new")
        }
    }

    func testArmedResumeIsDroppedByAnotherRequestOrAnotherSong() {
        withDefaults { defaults in
            let recorder = PlaylistResumeRecorder(ledger: PlaylistResumeLedger(defaults: defaults))
            recorder.arm(playlistID: "p", songID: "b", position: 133)
            recorder.begin(playlistID: "other")
            XCTAssertNil(recorder.takeStartPosition(for: "b"))

            recorder.arm(playlistID: "p", songID: "b", position: 133)
            recorder.begin(playlistID: "p")
            recorder.songChanged(to: "c", isMember: true, now: base)
            XCTAssertNil(recorder.takeStartPosition(for: "b"), "放上的不是那一首（比如马上按了下一首）")
        }
    }
}
