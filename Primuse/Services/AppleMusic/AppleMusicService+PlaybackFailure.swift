import Foundation
import MusicKit
import PrimuseKit

/// How a MusicKit start, queue edit or resume that failed is reported, and
/// what happens when the system player lost the queue Primuse installed.
extension AppleMusicService {
    enum QueueStartFailure: Error {
        case preparing(any Error)
        case playing(any Error)

        var underlyingError: any Error {
            switch self {
            case .preparing(let error), .playing(let error): error
            }
        }

        var failedWhilePlaying: Bool {
            if case .playing = self { return true }
            return false
        }

        var stage: String {
            failedWhilePlaying ? "play" : "prepare"
        }
    }

    func userFacingPlaybackFailure(
        _ error: any Error,
        catalogPlaybackWasVerified: Bool = false
    ) -> (message: String, stopsSource: Bool) {
        let underlying: any Error
        if let failure = error as? QueueStartFailure {
            underlying = failure.underlyingError
        } else {
            underlying = error
        }
        let tokenError = underlying as? MusicTokenRequestError
        let failure = AppleMusicPlaybackFailurePolicy.classify(
            underlying,
            catalogPlaybackWasVerified: catalogPlaybackWasVerified,
            authenticationRequired: tokenError == .userNotSignedIn || tokenError == .userTokenRevoked
        )
        let message: String
        switch failure {
        case .authenticationRequired:
            message = String(localized: "playback_error_apple_music_authentication")
        case .systemPlayerFailedAfterAccessCheck:
            message = String(localized: "playback_error_apple_music_start_after_access_check")
        case .systemPlayerFailed:
            message = String(localized: "playback_error_apple_music_generic")
        case .other:
            message = underlying.localizedDescription
        }
        return (message, failure.stopsSource)
    }

    func logQueueStartFailure(_ error: any Error, context: String) {
        let failure = error as? QueueStartFailure
        let underlying = failure?.underlyingError ?? error
        let nsError = underlying as NSError
        plog(
            "⚠️Apple Music \(context) failed at \(failure?.stage ?? "unknown") "
                + "(domain=\(nsError.domain), code=\(nsError.code)): \(nsError.localizedDescription)"
        )
    }

    /// The system player lost this request's queue. Returns true when the
    /// loss goes to a rebuild, now or on the next Play, instead of the error
    /// path; `AppleMusicQueueRebuildPolicy` decides which.
    @discardableResult
    func handleLostQueue(
        _ error: any Error,
        requestID: UUID,
        position: TimeInterval,
        trigger: AppleMusicQueueRebuildPolicy.Trigger
    ) -> Bool {
        guard let onQueueRebuildNeeded else { return false }
        let underlying = (error as? QueueStartFailure)?.underlyingError ?? error
        let decision = queueRebuildPolicy.decide(
            requestID: requestID,
            errorDomain: (underlying as NSError).domain,
            trigger: trigger,
            at: ProcessInfo.processInfo.systemUptime
        )
        guard decision != .keepErrorPath else { return false }
        let resumeAt = position.isFinite ? max(0, position) : 0
        let rebuildsNow = decision == .rebuildNow
        plog(
            "Apple Music lost its queue; \(rebuildsNow ? "rebuilding" : "next Play rebuilds") "
                + "at \(String(format: "%.1f", resumeAt))s"
        )
        if rebuildsNow { onQueueRebuildNeeded(requestID, resumeAt) }
        return true
    }
}
