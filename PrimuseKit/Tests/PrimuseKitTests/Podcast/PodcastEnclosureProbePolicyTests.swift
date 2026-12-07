import Foundation
import Testing
@testable import PrimuseKit

@Suite("Podcast enclosure probe policy")
struct PodcastEnclosureProbePolicyTests {
    private typealias Policy = PodcastEnclosureProbePolicy

    // MARK: - Budget

    @Test func eachHopGetsItsOwnTimeoutWhileTheChainProgresses() {
        let budget = Policy.Budget(startedAt: 100)
        // 链上第 1 跳、第 4 跳(已过 15 秒)都还是满额的单跳时限,不是从起点算的总时限。
        #expect(budget.hopTimeout(now: 100) == Policy.hopTimeout)
        #expect(budget.hopTimeout(now: 115) == Policy.hopTimeout)
    }

    @Test func lastHopIsClippedToTheChainBudgetAndThenStops() {
        let budget = Policy.Budget(startedAt: 0)
        let nearEnd = Policy.chainBudget - 2.5
        #expect(budget.hopTimeout(now: nearEnd) == 2.5)
        #expect(budget.hopTimeout(now: Policy.chainBudget - 0.5) == nil)
        #expect(budget.hopTimeout(now: Policy.chainBudget + 10) == nil)
    }

    @Test func clockGoingBackwardsDoesNotExtendTheBudget() {
        let budget = Policy.Budget(startedAt: 50)
        #expect(budget.hopTimeout(now: 40) == Policy.hopTimeout)
    }

    @Test func trackingChainsLongerThanTheGenericMediaLimitAreFollowed() {
        var budget = Policy.Budget(startedAt: 0)
        // redirect.mp3 → pdst.fm → vpixl → pscrb → swap.fm → simplecastaudio → CDN:六跳。
        var accepted: [Bool] = []
        for _ in 0..<(Policy.maximumRedirects + 1) {
            let ok = budget.noteRedirect()
            accepted.append(ok)
        }
        #expect(Policy.maximumRedirects > HTTPMediaRedirectRequestPolicy.maximumRedirects)
        #expect(accepted == Array(repeating: true, count: Policy.maximumRedirects) + [false])
        #expect(budget.redirects == Policy.maximumRedirects)
    }

    @Test func retriesOnceOnlyForTransientFailuresWithTimeLeft() {
        var budget = Policy.Budget(startedAt: 0)
        let permanent = budget.allowsRetry(isTransient: false, now: 1)
        #expect(!permanent)
        #expect(budget.retries == 0)
        let first = budget.allowsRetry(isTransient: true, now: 6)
        #expect(first)
        #expect(budget.retries == 1)
        let second = budget.allowsRetry(isTransient: true, now: 12)
        #expect(!second)

        var late = Policy.Budget(startedAt: 0)
        let tooLate = late.allowsRetry(isTransient: true, now: Policy.chainBudget - 0.5)
        #expect(!tooLate)
        #expect(late.retries == 0)
    }

    @Test func startupWaitIsShorterThanTheChainBudget() {
        // 起播先走,探测在后台还能跟完;单跳时限要放得下至少两跳。
        #expect(Policy.startupWait < Policy.chainBudget)
        #expect(Policy.startupWait >= 2 * Policy.hopTimeout)
    }

    // MARK: - Responses

    @Test func classifiesHopResponses() {
        #expect(Policy.classify(statusCode: 206, contentRange: "bytes 0-1/34809048", bodyLength: 2, hasLocation: false)
            == .ranged(totalLength: 34_809_048))
        #expect(Policy.classify(statusCode: 206, contentRange: "bytes 0-1/*", bodyLength: 2, hasLocation: false) == .wholeFile)
        #expect(Policy.classify(statusCode: 206, contentRange: nil, bodyLength: 2, hasLocation: false) == .wholeFile)
        #expect(Policy.classify(statusCode: 200, contentRange: nil, bodyLength: 65_536, hasLocation: false) == .wholeFile)
        for status in [301, 302, 303, 307, 308] {
            #expect(Policy.classify(statusCode: status, contentRange: nil, bodyLength: 0, hasLocation: true) == .redirect)
            #expect(Policy.classify(statusCode: status, contentRange: nil, bodyLength: 0, hasLocation: false)
                == .failed(statusCode: status))
        }
        #expect(Policy.classify(statusCode: 404, contentRange: nil, bodyLength: 0, hasLocation: false) == .failed(statusCode: 404))
    }

    // MARK: - Late result

    @Test func lateProbeRestartsOnlyAStartThatHasNotPlayed() {
        func restarts(range: Bool = true, total: Int64 = 1_000, current: Bool = true, playing: Bool = false,
                      intended: Bool = true, interrupted: Bool = false) -> Bool {
            Policy.restartsWithLateProbe(supportsRange: range, totalLength: total, startIsCurrent: current,
                                         isPlaying: playing, playbackIntended: intended,
                                         awaitingInterruptionEnd: interrupted)
        }
        #expect(restarts())
        #expect(!restarts(range: false))
        #expect(!restarts(total: 0))
        #expect(!restarts(current: false))
        #expect(!restarts(playing: true))
        #expect(!restarts(intended: false))
        #expect(!restarts(interrupted: true))
    }

    // MARK: - Lifetime

    private let probedAt = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func unsignedAddressKeepsTheDefaultLifetime() {
        let url = URL(string: "https://cdn.example.com/episodes/a/audio/128/default.mp3?aid=rss_feed&feed=abc")!
        #expect(Policy.expiry(of: url, probedAt: probedAt) == probedAt.addingTimeInterval(Policy.defaultLifetime))
    }

    @Test func signedAddressExpiresBeforeItsSignature() {
        let expires = Int(probedAt.timeIntervalSince1970) + 600
        let url = URL(string: "https://cdn.example.com/a.mp3?Expires=\(expires)&Signature=x")!
        #expect(Policy.expiry(of: url, probedAt: probedAt)
            == Date(timeIntervalSince1970: TimeInterval(expires) - Policy.expiryMargin))
    }

    @Test func longSignatureIsCappedAtTheDefaultLifetime() {
        let expires = Int(probedAt.timeIntervalSince1970) + 86_400
        let url = URL(string: "https://cdn.example.com/a.mp3?exp=\(expires)")!
        #expect(Policy.expiry(of: url, probedAt: probedAt) == probedAt.addingTimeInterval(Policy.defaultLifetime))
    }

    @Test func amazonAndTokenSignaturesAreRecognised() {
        // 2027-01-15T08:00:00Z 签发,有效 300 秒。
        let amz = URL(string: "https://bucket.s3.amazonaws.com/a.mp3?X-Amz-Date=20270115T080000Z&X-Amz-Expires=300")!
        #expect(Policy.signedExpiry(of: amz) == Date(timeIntervalSince1970: 1_800_000_300))
        let token = Int(probedAt.timeIntervalSince1970) + 900
        let akamai = URL(string: "https://cdn.example.com/a.mp3?hdnts=exp%3D\(token)~acl%3D%2F*~hmac%3Dabc")!
        #expect(Policy.expiry(of: akamai, probedAt: probedAt)
            == Date(timeIntervalSince1970: TimeInterval(token) - Policy.expiryMargin))
    }

    @Test func expiredSignatureIsNotReused() {
        let expired = Int(probedAt.timeIntervalSince1970) + 30
        let url = URL(string: "https://cdn.example.com/a.mp3?Expires=\(expired)")!
        #expect(Policy.expiry(of: url, probedAt: probedAt) == probedAt)
    }

    @Test func ordinaryNumbersAreNotMistakenForExpiry() {
        let url = URL(string: "https://cdn.example.com/a.mp3?exp=42&expires=soon&id=1800000600")!
        #expect(Policy.expiry(of: url, probedAt: probedAt) == probedAt.addingTimeInterval(Policy.defaultLifetime))
    }
}
