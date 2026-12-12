import Foundation
import Testing
@testable import PrimuseKit

@Suite("Apple Music queue rebuild policy")
struct AppleMusicQueueRebuildPolicyTests {
    private let playerDomain = AppleMusicQueueRecoveryPolicy.musicPlayerErrorDomain

    @Test("A failed edit while playing rebuilds at once and the lost queue is not resumed in place")
    func rebuildsPlayingQueueAtOnce() {
        var policy = AppleMusicQueueRebuildPolicy()
        let request = UUID()
        let decision = policy.decide(
            requestID: request, errorDomain: playerDomain, trigger: .queueEdit(wasPlaying: true), at: 0
        )
        #expect(decision == .rebuildNow)
        #expect(!policy.resumesInPlace(requestID: request, hasCurrentEntry: true))
    }

    @Test("A failed edit while paused waits for the next Play, which rebuilds")
    func pausedQueueWaitsForPlay() {
        var policy = AppleMusicQueueRebuildPolicy()
        let request = UUID()
        let editDecision = policy.decide(
            requestID: request, errorDomain: playerDomain, trigger: .queueEdit(wasPlaying: false), at: 0
        )
        #expect(editDecision == .rebuildOnNextPlay)
        #expect(!policy.resumesInPlace(requestID: request, hasCurrentEntry: true))
        let resumeDecision = policy.decide(requestID: request, errorDomain: playerDomain, trigger: .resume, at: 1)
        #expect(resumeDecision == .rebuildNow)
    }

    @Test("Automatic rebuilds are bounded; Play still rebuilds past the bound")
    func boundsAutomaticRebuilds() {
        var policy = AppleMusicQueueRebuildPolicy()
        for attempt in 0..<AppleMusicQueueRebuildPolicy.maximumAutomaticRebuilds {
            let decision = policy.decide(
                requestID: UUID(), errorDomain: playerDomain,
                trigger: .queueEdit(wasPlaying: true), at: TimeInterval(attempt * 30)
            )
            #expect(decision == .rebuildNow)
        }
        let request = UUID()
        let pastBound = policy.decide(
            requestID: request, errorDomain: playerDomain, trigger: .queueEdit(wasPlaying: true), at: 100
        )
        #expect(pastBound == .rebuildOnNextPlay)
        let resumeDecision = policy.decide(requestID: request, errorDomain: playerDomain, trigger: .resume, at: 101)
        #expect(resumeDecision == .rebuildNow)
    }

    @Test("Rebuilds spread far apart do not add up")
    func oldRebuildsExpire() {
        var policy = AppleMusicQueueRebuildPolicy()
        for attempt in 0..<AppleMusicQueueRebuildPolicy.maximumAutomaticRebuilds {
            _ = policy.decide(
                requestID: UUID(), errorDomain: playerDomain,
                trigger: .queueEdit(wasPlaying: true), at: TimeInterval(attempt)
            )
        }
        let afterWindow = policy.decide(
            requestID: UUID(), errorDomain: playerDomain,
            trigger: .queueEdit(wasPlaying: true), at: 2 + AppleMusicQueueRebuildPolicy.window
        )
        #expect(afterWindow == .rebuildNow)
    }

    @Test("Errors outside the system player keep their path and leave the queue resumable")
    func otherErrorsKeepTheirPath() {
        var policy = AppleMusicQueueRebuildPolicy()
        let request = UUID()
        for trigger in [AppleMusicQueueRebuildPolicy.Trigger.queueEdit(wasPlaying: true), .resume] {
            let decision = policy.decide(
                requestID: request, errorDomain: NSURLErrorDomain, trigger: trigger, at: 0
            )
            #expect(decision == .keepErrorPath)
        }
        #expect(policy.resumesInPlace(requestID: request, hasCurrentEntry: true))
    }

    @Test("Without a current entry there is nothing to resume in place")
    func missingCurrentEntryRebuilds() {
        let policy = AppleMusicQueueRebuildPolicy()
        #expect(!policy.resumesInPlace(requestID: UUID(), hasCurrentEntry: false))
        #expect(policy.resumesInPlace(requestID: UUID(), hasCurrentEntry: true))
    }

    @Test("A queue installed again after the loss resumes in place")
    func reinstalledQueueResumesInPlace() {
        var policy = AppleMusicQueueRebuildPolicy()
        let request = UUID()
        _ = policy.decide(
            requestID: request, errorDomain: playerDomain, trigger: .queueEdit(wasPlaying: false), at: 0
        )
        policy.recordInstalled(requestID: UUID())
        #expect(!policy.resumesInPlace(requestID: request, hasCurrentEntry: true))
        policy.recordInstalled(requestID: request)
        #expect(policy.resumesInPlace(requestID: request, hasCurrentEntry: true))
    }

    @Test("Losing one request's queue does not affect a later request")
    func laterRequestResumesInPlace() {
        var policy = AppleMusicQueueRebuildPolicy()
        _ = policy.decide(
            requestID: UUID(), errorDomain: playerDomain, trigger: .queueEdit(wasPlaying: false), at: 0
        )
        #expect(policy.resumesInPlace(requestID: UUID(), hasCurrentEntry: true))
    }
}
