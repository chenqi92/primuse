import Foundation

/// MusicKit can lose the queue Primuse installed: replacing it after a native
/// transition, or resuming it, fails inside the system player
/// (`MPMusicPlayerControllerErrorDomain`), and from then on every `play()`
/// fails the same way until a queue is installed again. Primuse then starts
/// the current song again from its own queue at the same position, as a
/// relaunch would.
///
/// A failed edit while the song was playing is rebuilt at once, within a
/// bound, so a player that keeps rejecting the queue cannot loop in the
/// background. A failed edit while paused, or one past the bound, waits for
/// the next Play: the pause may have come from a control Primuse never sees,
/// such as a headphone or lock-screen button. Other errors keep their
/// existing path.
public struct AppleMusicQueueRebuildPolicy: Equatable, Sendable {
    public static let maximumAutomaticRebuilds = 3
    public static let window: TimeInterval = 600

    public enum Trigger: Equatable, Sendable {
        /// Replacing the installed queue failed. `wasPlaying` tells whether
        /// playback was meant to continue through the edit.
        case queueEdit(wasPlaying: Bool)
        /// Play was asked for and resuming the installed queue failed.
        case resume
    }

    /// Replacing the native queue temporarily stops its clock. Take the intent
    /// from the transport before replacement, then only accept explicit changes.
    public struct EditIntent: Equatable, Sendable {
        public private(set) var trigger: Trigger

        public init(nativeIsPlaying: Bool, pausedByUser: Bool, interrupted: Bool) {
            trigger = .queueEdit(wasPlaying: nativeIsPlaying && !pausedByUser && !interrupted)
        }

        public var shouldPlay: Bool { trigger != .queueEdit(wasPlaying: false) }

        public mutating func pause() { trigger = .queueEdit(wasPlaying: false) }
        public mutating func requestPlay() { trigger = .resume }
    }

    public enum Decision: Equatable, Sendable {
        case keepErrorPath
        case rebuildNow
        case rebuildOnNextPlay
    }

    public private(set) var lostQueueRequestID: UUID?
    private var automaticRebuildTimes: [TimeInterval] = []

    public init() {}

    /// `uptime` is a monotonic clock reading in seconds.
    public mutating func decide(
        requestID: UUID,
        errorDomain: String,
        trigger: Trigger,
        at uptime: TimeInterval
    ) -> Decision {
        guard errorDomain == AppleMusicQueueRecoveryPolicy.musicPlayerErrorDomain else {
            return .keepErrorPath
        }
        lostQueueRequestID = requestID
        switch trigger {
        case .resume:
            return .rebuildNow
        case .queueEdit(let wasPlaying):
            guard wasPlaying else { return .rebuildOnNextPlay }
            automaticRebuildTimes.removeAll { uptime - $0 >= Self.window }
            guard automaticRebuildTimes.count < Self.maximumAutomaticRebuilds else {
                return .rebuildOnNextPlay
            }
            automaticRebuildTimes.append(uptime)
            return .rebuildNow
        }
    }

    /// A later edit that installs the queue again makes it resumable again.
    public mutating func recordInstalled(requestID: UUID) {
        if lostQueueRequestID == requestID { lostQueueRequestID = nil }
    }

    /// Resuming in place only works while MusicKit still holds a current
    /// entry of a queue it has not lost.
    public func resumesInPlace(requestID: UUID, hasCurrentEntry: Bool) -> Bool {
        hasCurrentEntry && lostQueueRequestID != requestID
    }
}
