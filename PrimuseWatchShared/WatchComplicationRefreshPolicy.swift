import AVFoundation
import Foundation

/// Complication timeline refresh deduplication policy for watchOS.
///
/// Tracks the continuous playback anchor (`now - elapsed / rate`) only when
/// playback position genuinely advances toward a known finite duration.
/// Live streams, zero-duration tracks, loading/buffering states, and tracks
/// clamped at their end have a static `elapsed` that would otherwise cause
/// `now - elapsed / rate` to drift +1s/s and trigger repeated
/// `WidgetCenter.reloadTimelines` storms.
struct WatchComplicationRefreshPolicy: Sendable {
    static let positionJumpThreshold: TimeInterval = 3

    struct Key: Equatable, Sendable {
        let songID: String
        let title: String
        let artist: String
        let isPlaying: Bool
        let isLiveStream: Bool
        let durationSeconds: Int
        let rateThousandths: Int
    }

    struct Decision: Equatable, Sendable {
        let shouldPublish: Bool
        let nextPosition: TimeInterval?
    }

    static func evaluate(
        key: Key,
        lastKey: Key?,
        lastPosition: TimeInterval?,
        hasPendingCover: Bool,
        isLiveStream: Bool,
        isLoading: Bool,
        isPlaying: Bool,
        duration: TimeInterval,
        elapsed: TimeInterval,
        playbackRate: Double,
        now: TimeInterval
    ) -> Decision {
        let safeRate = playbackRate.isFinite && playbackRate > 0 ? playbackRate : 1
        let safeElapsed = elapsed.isFinite ? max(0, elapsed) : 0
        let tracksPosition = !isLiveStream
            && !isLoading
            && duration.isFinite
            && duration > 0
            && (!isPlaying || safeElapsed < duration)

        let candidatePosition: TimeInterval?
        let positionJumped: Bool
        if tracksPosition {
            let computed = isPlaying ? now - safeElapsed / safeRate : safeElapsed
            candidatePosition = computed
            positionJumped = lastPosition.map { abs($0 - computed) > positionJumpThreshold } ?? true
        } else {
            candidatePosition = nil
            positionJumped = false
        }

        let shouldPublish = key != lastKey || positionJumped || hasPendingCover
        guard shouldPublish else {
            return Decision(shouldPublish: false, nextPosition: lastPosition)
        }
        return Decision(shouldPublish: true, nextPosition: candidatePosition)
    }
}

/// Classifies the local watchOS audio output route for offline playback UI.
enum WatchOfflineOutputRoute: Sendable {
    static func kind(portType: AVAudioSession.Port?) -> String {
        guard let portType else { return "watch" }
        return portType == .builtInSpeaker ? "watch" : "bluetooth"
    }
}
