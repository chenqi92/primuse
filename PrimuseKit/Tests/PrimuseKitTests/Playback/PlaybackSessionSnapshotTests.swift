import Foundation
import Testing
@testable import PrimuseKit

@Suite("Playback session persistence")
struct PlaybackSessionSnapshotTests {
    @Test("Music snapshots from older versions decode without media metadata")
    func decodesLegacyMusicSnapshot() throws {
        let snapshot = makeSnapshot()
        let data = try JSONEncoder().encode(snapshot)
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["radioStation", "radioStationOrderIDs", "podcastQueue"] { json.removeValue(forKey: key) }
        let decoded = try JSONDecoder().decode(
            PlaybackSessionSnapshot.self, from: JSONSerialization.data(withJSONObject: json)
        )
        #expect(decoded == snapshot)
    }

    @Test("File store round-trips the full shuffle context")
    func roundTripsSnapshot() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("primuse-playback-session-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        let snapshot = makeSnapshot()

        try store.save(snapshot)

        #expect(try store.load() == snapshot)
        try store.clear()
        #expect(try store.load() == nil)
    }

    @Test("Missing songs are removed without losing shuffle history")
    func filtersUnavailableSongs() throws {
        let snapshot = PlaybackSessionSnapshot(
            queueSongIDs: ["a", "b", "a", "c"],
            currentSongID: "a",
            currentIndex: 2,
            currentTime: 42,
            duration: 180,
            wasPlaying: true,
            shuffleEnabled: true,
            shuffledIndices: [1, 3, 2, 0],
            shufflePosition: 2,
            pendingNextShuffleIndices: [2, 0, 3, 1],
            repeatMode: .all,
            isAtTrackEnd: false
        )

        let plan = try #require(PlaybackSessionRestorationPolicy.plan(
            snapshot: snapshot,
            availableSongIDs: ["a", "c"]
        ))

        #expect(plan.queueSongIDs == ["a", "a", "c"])
        #expect(plan.currentIndex == 1)
        #expect(plan.shuffledIndices == [2, 1, 0])
        #expect(plan.shufflePosition == 1)
        #expect(plan.pendingNextShuffleIndices == [1, 0, 2])
        #expect(plan.currentTime == 42)
        #expect(plan.repeatMode == .all)
        #expect(!plan.shouldStartPlayback)
    }

    @Test("A previously playing snapshot restores paused")
    func playingSnapshotDoesNotAutoPlay() throws {
        var snapshot = makeSnapshot()
        snapshot.wasPlaying = true

        let plan = try #require(PlaybackSessionRestorationPolicy.plan(
            snapshot: snapshot,
            availableSongIDs: Set(snapshot.queueSongIDs)
        ))

        #expect(!plan.shouldStartPlayback)
    }

    @Test("Natural queue tail preserves the player selection and full queue")
    func naturalQueueTailRemainsRestorable() throws {
        var snapshot = makeSnapshot()
        snapshot.currentTime = snapshot.duration
        snapshot.isAtTrackEnd = true

        let plan = try #require(PlaybackSessionRestorationPolicy.plan(
            snapshot: snapshot,
            availableSongIDs: Set(snapshot.queueSongIDs)
        ))

        #expect(plan.queueSongIDs == snapshot.queueSongIDs)
        #expect(plan.currentIndex == snapshot.currentIndex)
        #expect(plan.queueSongIDs[plan.currentIndex] == snapshot.currentSongID)
        #expect(plan.isAtTrackEnd)
        #expect(!plan.shouldStartPlayback)
    }

    @Test("Near-start launch jitter restarts instead of exact-seek recovery")
    func nearStartProgressRestartsFromBeginning() throws {
        var snapshot = makeSnapshot()
        snapshot.currentTime = 0.27698302268981934

        let plan = try #require(PlaybackSessionRestorationPolicy.plan(
            snapshot: snapshot,
            availableSongIDs: Set(snapshot.queueSongIDs)
        ))

        #expect(plan.currentTime == 0)
    }

    @Test("Meaningful launch progress remains resumable")
    func meaningfulProgressIsPreserved() throws {
        var snapshot = makeSnapshot()
        snapshot.currentTime = PlaybackSessionRestorationPolicy.minimumMeaningfulResumeTime + 0.001

        let plan = try #require(PlaybackSessionRestorationPolicy.plan(
            snapshot: snapshot,
            availableSongIDs: Set(snapshot.queueSongIDs)
        ))

        #expect(plan.currentTime == snapshot.currentTime)
    }

    @Test("An unavailable current track rejects the stale session")
    func rejectsMissingCurrentTrack() {
        let snapshot = makeSnapshot()

        #expect(PlaybackSessionRestorationPolicy.plan(
            snapshot: snapshot,
            availableSongIDs: ["first", "third"]
        ) == nil)
    }

    @Test("A missing current track moves to the nearest following available song, from its beginning")
    func movesOffTheMissingCurrentTrack() throws {
        var snapshot = makeSnapshot()
        snapshot.queueSongIDs = ["first", "second", "current", "fourth", "fifth"]
        snapshot.currentIndex = 2
        snapshot.shuffleEnabled = false
        snapshot.shuffledIndices = []
        snapshot.shufflePosition = 0
        snapshot.pendingNextShuffleIndices = nil
        snapshot.isAtTrackEnd = true
        let available: Set<String> = ["first", "second", "fifth"]

        let moved = snapshot.movingOffMissingCurrentSong(availableSongIDs: available)
        let plan = try #require(PlaybackSessionRestorationPolicy.plan(snapshot: moved, availableSongIDs: available))

        #expect(plan.queueSongIDs == ["first", "second", "fifth"])
        #expect(plan.currentIndex == 2)
        #expect(plan.currentTime == 0)
        #expect(!plan.isAtTrackEnd)
        #expect(!plan.shouldStartPlayback)

        // Nothing follows it: go round to the start, as repeat-all would.
        let wrapped = snapshot.movingOffMissingCurrentSong(availableSongIDs: ["second"])
        #expect(wrapped.currentSongID == "second")
        #expect(wrapped.currentIndex == 1)
    }

    @Test("Under shuffle the following song is the next one of the shuffled round")
    func movesOffTheMissingCurrentTrackInShuffleOrder() throws {
        var snapshot = makeSnapshot()
        snapshot.queueSongIDs = ["a", "b", "c", "d"]
        snapshot.currentSongID = "b"
        snapshot.currentIndex = 1
        snapshot.shuffledIndices = [2, 1, 3, 0]
        snapshot.shufflePosition = 1
        snapshot.pendingNextShuffleIndices = nil
        let available: Set<String> = ["a", "c", "d"]

        let moved = snapshot.movingOffMissingCurrentSong(availableSongIDs: available)
        let plan = try #require(PlaybackSessionRestorationPolicy.plan(snapshot: moved, availableSongIDs: available))

        #expect(plan.queueSongIDs == ["a", "c", "d"])
        #expect(plan.queueSongIDs[plan.currentIndex] == "d")
        #expect(plan.shuffledIndices.map { plan.queueSongIDs[$0] } == ["c", "d", "a"])
        #expect(plan.shufflePosition == 1)
    }

    @Test("A present current track, an empty queue and an inconsistent snapshot are left alone")
    func keepsTheSnapshotWhenThereIsNothingToMove() {
        let snapshot = makeSnapshot()
        #expect(snapshot.movingOffMissingCurrentSong(availableSongIDs: ["current"]) == snapshot)
        #expect(snapshot.movingOffMissingCurrentSong(availableSongIDs: []) == snapshot)
        var inconsistent = snapshot
        inconsistent.currentIndex = 0
        #expect(inconsistent.movingOffMissingCurrentSong(availableSongIDs: ["third"]) == inconsistent)
    }

    @Test("Launch empty state cannot delete the snapshot before restoration")
    func preservesSnapshotUntilRestoreCompletes() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("primuse-playback-launch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        let snapshot = makeSnapshot()
        var lifecycle = PlaybackSessionRestoreLifecycle()
        try store.save(snapshot)

        if lifecycle.permitsEmptySessionClear { try store.clear() }
        #expect(try store.load() == snapshot)

        let restoreToken = lifecycle.begin()
        let token = try #require(restoreToken)
        if lifecycle.permitsEmptySessionClear { try store.clear() }
        #expect(try store.load() == snapshot)

        lifecycle.complete(token: token)
        if lifecycle.permitsEmptySessionClear { try store.clear() }
        #expect(try store.load() == nil)
    }

    @Test("A new playback intent invalidates an in-flight restore without discarding its fallback")
    func newPlaybackSupersedesRestore() throws {
        var lifecycle = PlaybackSessionRestoreLifecycle()
        let restoreToken = lifecycle.begin()
        let token = try #require(restoreToken)

        lifecycle.supersedeForPlaybackIntent()

        #expect(!lifecycle.permitsApply(token: token))
        #expect(!lifecycle.permitsEmptySessionClear)
        lifecycle.complete(token: token)
        #expect(lifecycle.phase == .superseded)

        lifecycle.didPersistCurrentSession()
        #expect(lifecycle.phase == .completed)
        #expect(lifecycle.permitsEmptySessionClear)
    }

    @Test("A restore that could not be attempted keeps the stored session out of the empty-player clear")
    func unattemptedRestoreDoesNotPermitClearing() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("primuse-playback-unattempted-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        let snapshot = makeSnapshot()
        try store.save(snapshot)
        var lifecycle = PlaybackSessionRestoreLifecycle()
        let began = lifecycle.begin()
        let token = try #require(began)

        lifecycle.completeWithoutAttempt(token: token)
        #expect(lifecycle.phase == .completed)
        #expect(lifecycle.restoreCouldNotBeAttempted)
        #expect(!lifecycle.permitsEmptySessionClear)
        if lifecycle.permitsEmptySessionClear { try store.clear() }
        #expect(try store.load() == snapshot)
    }

    @Test("An unattempted restore can be started again, and once it has looked the clear is permitted")
    func unattemptedRestoreIsRetriedAndThenSettles() throws {
        var lifecycle = PlaybackSessionRestoreLifecycle()
        let firstBegan = lifecycle.begin()
        let first = try #require(firstBegan)
        lifecycle.completeWithoutAttempt(token: first)
        #expect(lifecycle.unattemptedRetries == 0)

        let secondBegan = lifecycle.begin()
        let second = try #require(secondBegan)
        #expect(second != first)
        #expect(lifecycle.unattemptedRetries == 1)
        #expect(lifecycle.phase == .restoring)
        #expect(!lifecycle.permitsEmptySessionClear)
        lifecycle.completeWithoutAttempt(token: second)
        #expect(!lifecycle.permitsEmptySessionClear)

        let thirdBegan = lifecycle.begin()
        let third = try #require(thirdBegan)
        lifecycle.complete(token: third)
        #expect(!lifecycle.restoreCouldNotBeAttempted)
        #expect(lifecycle.permitsEmptySessionClear)
        #expect(lifecycle.begin() == nil, "a restore that looked is final")
    }

    @Test("An attempted restore that found nothing playable keeps clearing permitted")
    func attemptedRestoreWithNothingPlayableStillPermitsClearing() throws {
        var lifecycle = PlaybackSessionRestoreLifecycle()
        let began = lifecycle.begin()
        let token = try #require(began)
        lifecycle.complete(token: token)
        #expect(lifecycle.permitsEmptySessionClear)
        #expect(lifecycle.begin() == nil)
    }

    @Test("Starting something else or an explicit stop ends the protection of an unattempted restore")
    func userIntentEndsUnattemptedProtection() throws {
        var played = PlaybackSessionRestoreLifecycle()
        let playedBegan = played.begin()
        let playedToken = try #require(playedBegan)
        played.completeWithoutAttempt(token: playedToken)
        played.supersedeForPlaybackIntent()
        #expect(played.begin() == nil, "a retry never replaces what the user started")
        played.didPersistCurrentSession()
        #expect(played.permitsEmptySessionClear)

        var stopped = PlaybackSessionRestoreLifecycle()
        let stoppedBegan = stopped.begin()
        let stoppedToken = try #require(stoppedBegan)
        stopped.completeWithoutAttempt(token: stoppedToken)
        stopped.completeForPauseOrStopIntent()
        #expect(stopped.permitsEmptySessionClear)
    }

    @Test("An explicit stop cancels restoration and permits clearing")
    func explicitStopCancelsRestore() throws {
        var lifecycle = PlaybackSessionRestoreLifecycle()
        let restoreToken = lifecycle.begin()
        let token = try #require(restoreToken)

        lifecycle.completeForPauseOrStopIntent()

        #expect(!lifecycle.permitsApply(token: token))
        #expect(lifecycle.phase == .completed)
        #expect(lifecycle.permitsEmptySessionClear)
    }

    @Test("Launch autoplay waits for foreground restoration and runs only once")
    func launchAutoplayWaitsForForegroundRestoreAndOnlyRunsOnce() throws {
        var lifecycle = PlaybackSessionRestoreLifecycle()
        let decision1 = lifecycle.takeLaunchAutoplayDecision(enabled: true, isForeground: true, canResume: true)
        #expect(!decision1)
        let started = lifecycle.begin()
        let token = try #require(started)
        let decision2 = lifecycle.takeLaunchAutoplayDecision(enabled: true, isForeground: true, canResume: true)
        #expect(!decision2)
        lifecycle.complete(token: token)
        let decision3 = lifecycle.takeLaunchAutoplayDecision(enabled: true, isForeground: false, canResume: true)
        #expect(!decision3)
        let decision4 = lifecycle.takeLaunchAutoplayDecision(enabled: true, isForeground: true, canResume: true)
        #expect(decision4)
        let decision5 = lifecycle.takeLaunchAutoplayDecision(enabled: true, isForeground: true, canResume: true)
        #expect(!decision5)
    }

    @Test(arguments: ["disabled", "empty", "otherAudio", "pauseDuringRestore", "pauseAfterRestore", "playDuringRestore", "playAfterRestore"])
    func launchAutoplayRespectsPreferencesAndTransport(_ reason: String) throws {
        var lifecycle = PlaybackSessionRestoreLifecycle()
        let started = lifecycle.begin()
        let token = try #require(started)
        if reason == "pauseDuringRestore" { lifecycle.completeForPauseOrStopIntent() }
        if reason == "playDuringRestore" { lifecycle.supersedeForPlaybackIntent() }
        lifecycle.complete(token: token)
        if reason == "pauseAfterRestore" { lifecycle.completeForPauseOrStopIntent() }
        if reason == "playAfterRestore" { lifecycle.supersedeForPlaybackIntent() }
        if reason.hasPrefix("play") { lifecycle.didPersistCurrentSession() }
        let decision6 = lifecycle.takeLaunchAutoplayDecision(
            enabled: reason != "disabled", isForeground: true,
            canResume: reason != "empty", otherAudioIsPlaying: reason == "otherAudio"
        )
        #expect(!decision6)
        let decision7 = lifecycle.takeLaunchAutoplayDecision(enabled: true, isForeground: true, canResume: true)
        #expect(!decision7)
    }

    @Test("Invalid shuffle bookkeeping falls back to the selected occurrence")
    func repairsInvalidShuffleOrder() throws {
        var snapshot = makeSnapshot()
        snapshot.shuffledIndices = [0, 0, 2]
        snapshot.shufflePosition = 1

        let plan = try #require(PlaybackSessionRestorationPolicy.plan(
            snapshot: snapshot,
            availableSongIDs: Set(snapshot.queueSongIDs)
        ))

        #expect(plan.shuffledIndices == [1, 0, 2])
        #expect(plan.shufflePosition == 0)
        #expect(plan.pendingNextShuffleIndices == [2, 0, 1])
    }

    @Test("A shuffle round continued from the library restores in its saved order, not in queue order")
    func restoresRoundContinuedFromTheLibrary() throws {
        // 前一轮放的是 0...3,放完以后从整库续上 4...7:这一轮只有放完时正在放的 2 和续进来的四首,正在放 6。
        let ids = (0..<8).map { "s\($0)" }
        let snapshot = PlaybackSessionSnapshot(
            queueSongIDs: ids, currentSongID: "s6", currentIndex: 6,
            currentTime: 30, duration: 180, wasPlaying: true,
            shuffleEnabled: true, shuffledIndices: [2, 5, 6, 4, 7], shufflePosition: 2,
            repeatMode: .off, isAtTrackEnd: false
        )

        let plan = try #require(PlaybackSessionRestorationPolicy.plan(snapshot: snapshot, availableSongIDs: Set(ids)))
        #expect(plan.shuffleEnabled)
        #expect(plan.shuffledIndices == [2, 5, 6, 4, 7])
        #expect(plan.shufflePosition == 2)

        // 续进来的歌少了一首:其余照存下的先后。
        let trimmed = try #require(PlaybackSessionRestorationPolicy.plan(
            snapshot: snapshot, availableSongIDs: Set(ids).subtracting(["s4"])
        ))
        #expect(trimmed.queueSongIDs == ["s0", "s1", "s2", "s3", "s5", "s6", "s7"])
        #expect(trimmed.shuffledIndices == [2, 4, 5, 6])
        #expect(trimmed.shufflePosition == 2)
    }

    @Test("Music launch position preference defaults to true and resets only music progress when disabled")
    func musicPositionPreferenceControlsLaunchProgressByListeningSpace() throws {
        let suiteName = "primuse.test.launchPosition.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(PlaybackSessionRestorationPolicy.remembersMusicPositionOnLaunch(in: defaults))
        defaults.set(false, forKey: PlaybackSessionRestorationPolicy.remembersMusicPositionOnLaunchKey)
        #expect(!PlaybackSessionRestorationPolicy.remembersMusicPositionOnLaunch(in: defaults))

        let snapshot = makeSnapshot()
        let available = Set(snapshot.queueSongIDs)

        let musicReset = try #require(PlaybackSessionRestorationPolicy.plan(
            snapshot: snapshot,
            availableSongIDs: available,
            listeningSpace: .music,
            remembersMusicPositionOnLaunch: false
        ))
        #expect(musicReset.queueSongIDs == snapshot.queueSongIDs)
        #expect(musicReset.currentIndex == snapshot.currentIndex)
        #expect(musicReset.shuffledIndices == snapshot.shuffledIndices)
        #expect(musicReset.shufflePosition == snapshot.shufflePosition)
        #expect(musicReset.currentTime == 0)

        let musicRemembered = try #require(PlaybackSessionRestorationPolicy.plan(
            snapshot: snapshot,
            availableSongIDs: available,
            listeningSpace: .music,
            remembersMusicPositionOnLaunch: true
        ))
        #expect(musicRemembered.currentTime == 75)

        for spokenSpace in [ListeningSpace.spokenWord, ListeningSpace.podcast] {
            let spokenPlan = try #require(PlaybackSessionRestorationPolicy.plan(
                snapshot: snapshot,
                availableSongIDs: available,
                listeningSpace: spokenSpace,
                remembersMusicPositionOnLaunch: false
            ))
            #expect(spokenPlan.currentIndex == snapshot.currentIndex)
            #expect(spokenPlan.currentTime == 75)
        }
    }

    private func makeSnapshot() -> PlaybackSessionSnapshot {
        PlaybackSessionSnapshot(
            queueSongIDs: ["first", "current", "third"],
            currentSongID: "current",
            currentIndex: 1,
            currentTime: 75,
            duration: 240,
            wasPlaying: false,
            shuffleEnabled: true,
            shuffledIndices: [0, 1, 2],
            shufflePosition: 1,
            pendingNextShuffleIndices: [2, 0, 1],
            repeatMode: .all,
            isAtTrackEnd: false,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }
}
