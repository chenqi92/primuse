#if os(iOS)
import ActivityKit
import Foundation
import PrimuseKit
import UIKit

/// Ends any orphaned lyrics Live Activities left behind by a prior app process
/// (including across upgrades from builds where the feature gate was enabled).
@MainActor
enum LyricsLiveActivityLaunchCleanup {
    static func cleanupOrphanedActivities() {
        #if DEBUG
        LyricsLiveActivityService.shared.cleanupOrphanedActivitiesOnLaunch()
        #else
        Task.detached(priority: .utility) {
            for existing in Activity<LyricsActivityAttributes>.activities {
                await existing.end(nil, dismissalPolicy: .immediate)
            }
        }
        #endif
    }
}

#if DEBUG
/// Local feasibility probe; no production demand until background rendering is verified.
@MainActor
final class LyricsLiveActivityService {
    static let shared = LyricsLiveActivityService()
    static let isProbeEnabled = ProcessInfo.processInfo.arguments.contains("-PrimuseLyricsActivityProbe")

    private var stateMachine = LyricsLiveActivityStateMachine()
    private var latest: LyricsActivityAttributes.ContentState?
    private var worker: Task<Void, Never>?
    private var revision: UInt64 = 0

    func cleanupOrphanedActivitiesOnLaunch() {
        revision &+= 1
        scheduleWorker()
    }

    func resetDismissal() {
        stateMachine.resetDismissal()
        guard Self.isProbeEnabled, latest != nil else { return }
        revision &+= 1
        scheduleWorker()
    }

    func publish(_ state: LyricsActivityAttributes.ContentState?) {
        guard Self.isProbeEnabled else { return }
        latest = state
        revision &+= 1
        scheduleWorker()
    }

    private func scheduleWorker() {
        guard worker == nil else { return }
        worker = Task { @MainActor in
            defer { worker = nil }
            var appliedRevision: UInt64 = 0
            while appliedRevision != revision {
                appliedRevision = revision
                await reconcile()
            }
        }
    }

    private func reconcile() async {
        if stateMachine.consumeLaunchOrphanCleanup() {
            await Self.endAllActivities()
        }
        guard Self.isProbeEnabled else { return }

        let snapshot = latest.map {
            LyricsLiveActivityStateMachine.Snapshot(
                songID: $0.songID,
                title: $0.title,
                artist: $0.artist,
                lyric: $0.lyric,
                isPlaying: $0.isPlaying
            )
        }
        let observed = Self.observeActivity(preferredID: stateMachine.activityID)
        let action = stateMachine.reconcile(
            areActivitiesEnabled: ActivityAuthorizationInfo().areActivitiesEnabled,
            isAppActive: UIApplication.shared.applicationState == .active,
            latest: snapshot,
            observed: observed
        )

        switch action {
        case .endAll:
            await Self.endAllActivities()
        case .update(let id, let state):
            let content = ActivityContent(
                state: Self.contentState(from: state),
                staleDate: Date().addingTimeInterval(20)
            )
            await Self.update(activityID: id, content: content)
            plog("[LyricsActivityProbe] update completed playing=\(state.isPlaying) background=\(UIApplication.shared.applicationState != .active) line=\(state.lyric)")
        case .request(let state):
            let content = ActivityContent(
                state: Self.contentState(from: state),
                staleDate: Date().addingTimeInterval(20)
            )
            do {
                let id = try Activity.request(
                    attributes: LyricsActivityAttributes(),
                    content: content,
                    pushType: nil
                ).id
                stateMachine.didRequestActivity(id: id, state: state)
                plog("[LyricsActivityProbe] activity requested")
            } catch {
                plog("[LyricsActivityProbe] request failed: \(error)")
            }
        case .none:
            break
        }
    }

    private nonisolated static func contentState(
        from snapshot: LyricsLiveActivityStateMachine.Snapshot
    ) -> LyricsActivityAttributes.ContentState {
        .init(
            songID: snapshot.songID,
            title: snapshot.title,
            artist: snapshot.artist,
            lyric: snapshot.lyric,
            isPlaying: snapshot.isPlaying
        )
    }

    private nonisolated static func observeActivity(
        preferredID: String?
    ) -> LyricsLiveActivityStateMachine.ObservedActivityState {
        let activities = Activity<LyricsActivityAttributes>.activities
        if let preferredID {
            guard let tracked = activities.first(where: { $0.id == preferredID }) else {
                return .missing
            }
            if tracked.activityState == .dismissed || tracked.activityState == .ended {
                return .endedOrDismissed(id: tracked.id)
            }
            return .active(id: tracked.id)
        }
        guard let live = activities.first(where: {
            $0.activityState != .dismissed && $0.activityState != .ended
        }) else {
            return .missing
        }
        return .active(id: live.id)
    }

    private nonisolated static func endAllActivities() async {
        for existing in Activity<LyricsActivityAttributes>.activities {
            await existing.end(nil, dismissalPolicy: .immediate)
        }
    }

    private nonisolated static func update(
        activityID: String,
        content: ActivityContent<LyricsActivityAttributes.ContentState>
    ) async {
        guard let activity = Activity<LyricsActivityAttributes>.activities.first(where: {
            $0.id == activityID
        }) else { return }
        await activity.update(content)
    }
}
#endif
#endif
