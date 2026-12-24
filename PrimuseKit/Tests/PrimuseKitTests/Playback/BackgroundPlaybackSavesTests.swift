import Foundation
import os
import Testing
@testable import PrimuseKit

/// 锁着屏放一个小时的歌,「听到哪了」写了几次、写在哪里。写在 `UserDefaults.standard` 里的每一次都会让藏着的
/// 整棵界面重算一遍,所以那里一次都不许写;自己那份文件里也不必隔十几秒就写。
@Suite("Background playback saves", .serialized)
@MainActor
struct BackgroundPlaybackSavesTests {
    /// 数写了几次的偏好文件。
    private final class CountingDefaults: UserDefaults, @unchecked Sendable {
        private let count = OSAllocatedUnfairLock(initialState: 0)
        var writes: Int { count.withLock { $0 } }

        override func set(_ value: Any?, forKey defaultName: String) {
            count.withLock { $0 += 1 }
            super.set(value, forKey: defaultName)
        }
    }

    private let start = Date(timeIntervalSince1970: 2_000_000)
    private static let songs = 18
    private static let songLength = 200.0

    private func withDefaults(_ body: (CountingDefaults) throws -> Void) throws {
        let suite = "BackgroundPlaybackSavesTests-\(UUID().uuidString)"
        let defaults = try #require(CountingDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    /// 18 首、每首 200 秒,时钟每半秒走一格。
    private func listenForAnHour(_ recorder: PlaylistResumeRecorder, every interval: TimeInterval) {
        recorder.begin(playlistID: "evening")
        for song in 0..<Self.songs {
            let began = start.addingTimeInterval(Double(song) * Self.songLength)
            recorder.songChanged(to: "song-\(song)", isMember: true, duration: Self.songLength, now: began)
            for tick in 1..<Int(Self.songLength * 2) {
                let position = Double(tick) / 2
                recorder.progress(
                    songID: "song-\(song)", position: position, duration: Self.songLength, force: false,
                    every: interval, now: began.addingTimeInterval(position)
                )
            }
        }
    }

    @Test func anHourInTheBackgroundSavesThePlaylistPositionOnceAMinuteAndAtEverySong() throws {
        try withDefaults { defaults in
            let ledger = PlaylistResumeLedger(defaults: defaults), recorder = PlaylistResumeRecorder(ledger: ledger)
            listenForAnHour(recorder, every: PlaylistResumePolicy.backgroundSaveInterval)
            // 每首:放上时一次,60、120、180 秒各一次。
            #expect(defaults.writes == Self.songs * 4)
            #expect(ledger.point(for: "evening")?.songID == "song-17", "the song itself is never late")
            #expect(ledger.point(for: "evening")?.position == 180)

            let paused = start.addingTimeInterval(Double(Self.songs) * Self.songLength)
            recorder.progress(songID: "song-17", position: 199, duration: Self.songLength, force: true,
                              every: PlaylistResumePolicy.backgroundSaveInterval, now: paused)
            #expect(ledger.point(for: "evening")?.position == 199, "pausing saves at once")
        }
    }

    @Test func theForegroundKeepsItsFinerPace() throws {
        try withDefaults { defaults in
            listenForAnHour(PlaylistResumeRecorder(ledger: PlaylistResumeLedger(defaults: defaults)),
                            every: PlaylistResumePolicy.saveInterval)
            #expect(defaults.writes == Self.songs * 14)
        }
    }

    @Test func theRecordInUseStaysOutOfTheSettingsEveryPageWatches() {
        let playlist = "playlist-\(UUID().uuidString)"
        PlaylistResumeLedger.shared.save(PlaylistResumePoint(playlistID: playlist, songID: "song", position: 42))
        defer { PlaylistResumeLedger.shared.remove(playlistID: playlist) }
        let isSeparate = PlaybackProgressDefaults.store !== UserDefaults.standard
        #expect(isSeparate)
        #expect(UserDefaults.standard.object(forKey: PlaylistResumeLedger.storageKey) == nil)
        #expect(PlaylistResumeLedger(defaults: PlaybackProgressDefaults.store).point(for: playlist)?.position == 42)
    }

    @Test func positionsFromTheOlderVersionMoveOverAndTheNewerCopyOfOnePlaylistWins() throws {
        try withDefaults { legacy in
            try withDefaults { store in
                func point(_ playlist: String, _ song: String, _ seconds: Double) -> PlaylistResumePoint {
                    PlaylistResumePoint(playlistID: playlist, songID: song, position: 30, updatedAt: start.addingTimeInterval(seconds))
                }
                let key = PlaylistResumeLedger.storageKey
                legacy.set(try JSONEncoder().encode([
                    point("both", "older", 0), point("only-there", "kept", 1), point("went-back", "after-the-downgrade", 9),
                ]), forKey: key)
                store.set(try JSONEncoder().encode([point("both", "newer", 5), point("went-back", "before", 2)]), forKey: key)

                let ledger = PlaylistResumeLedger(defaults: store, adopting: legacy)
                #expect(ledger.point(for: "both")?.songID == "newer")
                #expect(ledger.point(for: "only-there")?.songID == "kept")
                #expect(ledger.point(for: "went-back")?.songID == "after-the-downgrade")
                #expect(legacy.object(forKey: key) == nil, "nothing is left to be moved again")
                #expect(PlaylistResumeLedger(defaults: store).point(for: "only-there")?.songID == "kept", "on disk already")
            }
        }
    }

    @Test func movingValuesKeepsWhatTheNewFileAlreadyHolds() throws {
        try withDefaults { legacy in
            try withDefaults { store in
                legacy.set("from before", forKey: "moved")
                legacy.set("stale", forKey: "known")
                legacy.set("not ours", forKey: "other")
                store.set("current", forKey: "known")
                let returnsTheNewOne = PlaybackProgressDefaults.migrating(
                    ["moved", "known", "missing"], from: legacy, to: store
                ) === store
                #expect(returnsTheNewOne)
                #expect(store.string(forKey: "moved") == "from before")
                #expect(store.string(forKey: "known") == "current")
                #expect(store.object(forKey: "missing") == nil)
                #expect(legacy.object(forKey: "moved") == nil)
                #expect(legacy.object(forKey: "known") == nil)
                #expect(legacy.string(forKey: "other") == "not ours")
                _ = PlaybackProgressDefaults.migrating(["other"], from: legacy, to: legacy)
                #expect(legacy.string(forKey: "other") == "not ours", "one file for both: nothing to move")
            }
        }
    }
}
