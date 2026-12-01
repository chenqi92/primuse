import Foundation
import Testing
@testable import PrimuseKit

@Suite("ListenBrainz 401 circuit breaker policy")
struct ListenBrainzUnauthorizedPolicyTests {
    @Test("Trips credential circuit breaker after 3 consecutive 401 responses even when validate-token returns valid")
    func tripsAfterThreeConsecutiveValidDisagreements() {
        var state = ListenBrainzUnauthorizedPolicy.State()
        let fp = "lb-fingerprint-a"

        #expect(state.recordUnauthorized(fingerprint: fp, validated: true) == .deferRetry(attempt: 1, delay: 300))
        #expect(state.recordUnauthorized(fingerprint: fp, validated: true) == .deferRetry(attempt: 2, delay: 900))
        #expect(state.recordUnauthorized(fingerprint: fp, validated: true) == .tripCredentialCircuitBreaker(attempt: 3, cooldownDelay: 86_400))
    }

    @Test("Enters 24h long backoff after 3 consecutive 401 responses when validation is unavailable")
    func entersLongBackoffWhenValidationUnavailable() {
        var state = ListenBrainzUnauthorizedPolicy.State()
        let fp = "lb-fingerprint-unavailable"

        #expect(state.recordUnauthorized(fingerprint: fp, validated: nil) == .deferRetry(attempt: 1, delay: 300))
        #expect(state.recordUnauthorized(fingerprint: fp, validated: nil) == .deferRetry(attempt: 2, delay: 900))
        #expect(state.recordUnauthorized(fingerprint: fp, validated: nil) == .longBackoff(attempt: 3, delay: 86_400))
    }

    @Test("Explicit invalid validation rejects immediately and successful submission resets counter")
    func resetsOnSuccessAndIsolatesFingerprints() {
        var state = ListenBrainzUnauthorizedPolicy.State()
        let fpA = "token-a"
        let fpB = "token-b"

        _ = state.recordUnauthorized(fingerprint: fpA, validated: true)
        _ = state.recordUnauthorized(fingerprint: fpA, validated: true)
        #expect(state.consecutiveCount(for: fpA) == 2)

        // Independent account starts at attempt 1.
        #expect(state.recordUnauthorized(fingerprint: fpB, validated: true) == .deferRetry(attempt: 1, delay: 300))

        // Success clears fpA so a later transient 401 starts at attempt 1 again.
        state.recordSuccess(fingerprint: fpA)
        #expect(state.consecutiveCount(for: fpA) == 0)
        #expect(state.recordUnauthorized(fingerprint: fpA, validated: true) == .deferRetry(attempt: 1, delay: 300))

        // Explicit valid=false rejects immediately.
        #expect(state.recordUnauthorized(fingerprint: fpA, validated: false) == .rejectImmediately)
        #expect(state.consecutiveCount(for: fpA) == 0)
    }
}
