import Foundation
import Testing
@testable import PrimuseKit

@Suite("Lyrics Live Activity state machine (WG-06)")
struct LyricsLiveActivityStateMachineTests {
    private func snapshot(songID: String, lyric: String = "Line", isPlaying: Bool = true) -> LyricsLiveActivityStateMachine.Snapshot {
        .init(songID: songID, title: "Title \(songID)", artist: "Artist", lyric: lyric, isPlaying: isPlaying)
    }

    @Test("Launch orphan cleanup runs exactly once before accepting live session state")
    func launchOrphanCleanupRunsOnce() {
        var sm = LyricsLiveActivityStateMachine()
        #expect(sm.consumeLaunchOrphanCleanup() == true)
        #expect(sm.consumeLaunchOrphanCleanup() == false)
    }

    @Test("Dismissing an activity suppresses recreation for the same song but resets on song change")
    func dismissalIsScopedToSongAndResetsOnTrackChange() {
        var sm = LyricsLiveActivityStateMachine()
        _ = sm.consumeLaunchOrphanCleanup()

        let songA1 = snapshot(songID: "song-A", lyric: "Verse 1")
        let req1 = sm.reconcile(areActivitiesEnabled: true, isAppActive: true, latest: songA1, observed: .missing)
        #expect(req1 == .request(state: songA1))
        sm.didRequestActivity(id: "act-1", state: songA1)

        // Identical state is deduplicated.
        #expect(sm.reconcile(
            areActivitiesEnabled: true, isAppActive: true, latest: songA1, observed: .active(id: "act-1")
        ) == .none)

        // New lyric on Song A updates existing activity.
        let songA2 = snapshot(songID: "song-A", lyric: "Verse 2")
        #expect(sm.reconcile(
            areActivitiesEnabled: true, isAppActive: true, latest: songA2, observed: .active(id: "act-1")
        ) == .update(id: "act-1", state: songA2))

        // User dismisses Live Activity on Lock Screen during Song A.
        let songA3 = snapshot(songID: "song-A", lyric: "Verse 3")
        #expect(sm.reconcile(
            areActivitiesEnabled: true, isAppActive: true, latest: songA3, observed: .endedOrDismissed(id: "act-1")
        ) == .none)
        #expect(sm.isDismissed)
        #expect(sm.dismissedSongID == "song-A")

        // Subsequent updates for Song A stay suppressed (user dismissal respected).
        let songA4 = snapshot(songID: "song-A", lyric: "Verse 4")
        #expect(sm.reconcile(
            areActivitiesEnabled: true, isAppActive: true, latest: songA4, observed: .missing
        ) == .none)

        // Advancing to Song B clears dismissal and requests a new Live Activity (no permanent lock-out!),
        // even when ActivityKit still retains the historical `.endedOrDismissed` entry for act-1.
        let songB = snapshot(songID: "song-B", lyric: "Chorus")
        #expect(sm.reconcile(
            areActivitiesEnabled: true, isAppActive: true, latest: songB, observed: .endedOrDismissed(id: "act-1")
        ) == .request(state: songB))
        #expect(!sm.isDismissed)
    }

    @Test("Lingering endedOrDismissed activity remnant does not break resetDismissal on same song")
    func lingeringEndedRemnantDoesNotBreakResetDismissal() {
        var sm = LyricsLiveActivityStateMachine()
        _ = sm.consumeLaunchOrphanCleanup()

        let songA = snapshot(songID: "song-A", lyric: "Line 1")
        _ = sm.reconcile(areActivitiesEnabled: true, isAppActive: true, latest: songA, observed: .missing)
        sm.didRequestActivity(id: "act-1", state: songA)

        // User dismisses act-1; ActivityKit keeps act-1 with `.dismissed` in `Activity.activities`.
        #expect(sm.reconcile(
            areActivitiesEnabled: true, isAppActive: true, latest: songA, observed: .endedOrDismissed(id: "act-1")
        ) == .none)
        #expect(sm.dismissedSongID == "song-A")

        // While still on Song A, the lingering `.endedOrDismissed` remnant keeps it suppressed.
        #expect(sm.reconcile(
            areActivitiesEnabled: true, isAppActive: true, latest: songA, observed: .endedOrDismissed(id: "act-1")
        ) == .none)

        // Explicit resetDismissal() must allow requesting a fresh activity even if act-1 remnant is still observed.
        sm.resetDismissal()
        #expect(!sm.isDismissed)
        #expect(sm.reconcile(
            areActivitiesEnabled: true, isAppActive: true, latest: songA, observed: .endedOrDismissed(id: "act-1")
        ) == .request(state: songA))
        #expect(sm.dismissedSongID == nil)
    }

    @Test("Stopping playback or explicitly resetting dismissal clears the dismissed state")
    func stopAndExplicitResetClearDismissal() {
        var sm = LyricsLiveActivityStateMachine()
        _ = sm.consumeLaunchOrphanCleanup()

        let songA = snapshot(songID: "song-A", lyric: "Line 1")
        _ = sm.reconcile(areActivitiesEnabled: true, isAppActive: true, latest: songA, observed: .missing)
        sm.didRequestActivity(id: "act-1", state: songA)

        // Disappeared activity while still on Song A marks Song A dismissed.
        #expect(sm.reconcile(
            areActivitiesEnabled: true, isAppActive: true, latest: songA, observed: .missing
        ) == .none)
        #expect(sm.dismissedSongID == "song-A")

        // Explicit reset allows recreating even for Song A.
        sm.resetDismissal()
        #expect(!sm.isDismissed)
        #expect(sm.reconcile(
            areActivitiesEnabled: true, isAppActive: true, latest: songA, observed: .missing
        ) == .request(state: songA))
        sm.didRequestActivity(id: "act-2", state: songA)

        // Dismiss again, then stop playback (latest == nil): ends all and clears dismissal.
        _ = sm.reconcile(
            areActivitiesEnabled: true, isAppActive: true, latest: songA, observed: .endedOrDismissed(id: "act-2")
        )
        #expect(sm.isDismissed)
        #expect(sm.reconcile(
            areActivitiesEnabled: true, isAppActive: true, latest: nil, observed: .missing
        ) == .endAll)
        #expect(!sm.isDismissed)

        // Restarting Song A after a full stop requests cleanly.
        #expect(sm.reconcile(
            areActivitiesEnabled: true, isAppActive: true, latest: songA, observed: .missing
        ) == .request(state: songA))
    }

    @Test("Dismissal noticed right as track switches to Song B does not suppress Song B")
    func dismissalCoincidingWithTrackSwitchAllowsNewSong() {
        var sm = LyricsLiveActivityStateMachine()
        _ = sm.consumeLaunchOrphanCleanup()

        let songA = snapshot(songID: "song-A", lyric: "End")
        _ = sm.reconcile(areActivitiesEnabled: true, isAppActive: true, latest: songA, observed: .missing)
        sm.didRequestActivity(id: "act-1", state: songA)

        let songB = snapshot(songID: "song-B", lyric: "Start")
        #expect(sm.reconcile(
            areActivitiesEnabled: true, isAppActive: true, latest: songB, observed: .endedOrDismissed(id: "act-1")
        ) == .request(state: songB))
        #expect(sm.dismissedSongID == nil)
    }

    @Test("Request is suppressed when app is backgrounded or paused")
    func requestRequiresForegroundAndPlaying() {
        var sm = LyricsLiveActivityStateMachine()
        _ = sm.consumeLaunchOrphanCleanup()

        let playing = snapshot(songID: "song-A", isPlaying: true)
        #expect(sm.reconcile(
            areActivitiesEnabled: true, isAppActive: false, latest: playing, observed: .missing
        ) == .none)

        let paused = snapshot(songID: "song-A", isPlaying: false)
        #expect(sm.reconcile(
            areActivitiesEnabled: true, isAppActive: true, latest: paused, observed: .missing
        ) == .none)
    }
}
