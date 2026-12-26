import Foundation

/// Pure reconciliation state machine for lyrics Live Activities.
///
/// Enforces:
/// 1. One-time cleanup of orphaned activities left behind by a previous process launch.
/// 2. Scoped dismissal: dismissing a Live Activity suppresses recreation only for
///    that `songID`, resetting automatically on track change, playback stop, or
///    explicit re-enable rather than locking out Live Activities for the entire session.
public struct LyricsLiveActivityStateMachine: Sendable {
    public struct Snapshot: Equatable, Sendable {
        public let songID: String
        public let title: String
        public let artist: String
        public let lyric: String
        public let isPlaying: Bool

        public init(songID: String, title: String, artist: String, lyric: String, isPlaying: Bool) {
            self.songID = songID
            self.title = title
            self.artist = artist
            self.lyric = lyric
            self.isPlaying = isPlaying
        }
    }

    public enum ObservedActivityState: Equatable, Sendable {
        case active(id: String)
        case endedOrDismissed(id: String)
        case missing
    }

    public enum Action: Equatable, Sendable {
        case endAll
        case update(id: String, state: Snapshot)
        case request(state: Snapshot)
        case none
    }

    public private(set) var activityID: String?
    public private(set) var lastSent: Snapshot?
    public private(set) var dismissedSongID: String?
    public private(set) var didCleanOrphans = false

    public init() {}

    public var isDismissed: Bool { dismissedSongID != nil }

    public mutating func resetDismissal() {
        dismissedSongID = nil
    }

    /// Called once on app launch to clear orphaned activities from any prior session.
    /// Returns `true` when the caller should end all existing system activities.
    public mutating func consumeLaunchOrphanCleanup() -> Bool {
        guard !didCleanOrphans else { return false }
        didCleanOrphans = true
        activityID = nil
        lastSent = nil
        dismissedSongID = nil
        return true
    }

    public mutating func reconcile(
        areActivitiesEnabled: Bool,
        isAppActive: Bool,
        latest: Snapshot?,
        observed: ObservedActivityState
    ) -> Action {
        if !didCleanOrphans {
            didCleanOrphans = true
            activityID = nil
            lastSent = nil
        }

        guard areActivitiesEnabled, let latest else {
            activityID = nil
            lastSent = nil
            dismissedSongID = nil
            return .endAll
        }

        // Switching to a different track clears any dismissal scoped to the previous track.
        if let dismissedSongID, dismissedSongID != latest.songID {
            self.dismissedSongID = nil
        }

        switch observed {
        case .endedOrDismissed:
            if activityID != nil {
                let dismissedID = lastSent?.songID ?? latest.songID
                activityID = nil
                lastSent = nil
                if dismissedID == latest.songID {
                    dismissedSongID = dismissedID
                    return .none
                }
                dismissedSongID = nil
            }
            guard dismissedSongID == nil, isAppActive, latest.isPlaying else {
                return .none
            }
            return .request(state: latest)
        case .active(let id):
            activityID = id
            guard latest != lastSent else { return .none }
            lastSent = latest
            return .update(id: id, state: latest)
        case .missing:
            if activityID != nil {
                let dismissedID = lastSent?.songID ?? latest.songID
                activityID = nil
                lastSent = nil
                if dismissedID == latest.songID {
                    dismissedSongID = dismissedID
                    return .none
                }
                dismissedSongID = nil
            }
            guard dismissedSongID == nil, isAppActive, latest.isPlaying else {
                return .none
            }
            return .request(state: latest)
        }
    }

    public mutating func didRequestActivity(id: String, state: Snapshot) {
        activityID = id
        lastSent = state
        dismissedSongID = nil
    }
}
