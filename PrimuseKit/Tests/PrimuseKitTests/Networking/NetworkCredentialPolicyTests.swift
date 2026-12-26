import Foundation
import Testing
@testable import PrimuseKit

@Suite("Network credential policy")
struct NetworkCredentialPolicyTests {
    @Test("Passwords preserve surrounding whitespace and symbols")
    func passwordPreservesOriginalBytes() {
        let passwords = [
            " leading",
            "trailing ",
            " both ",
            "\tline\n",
            " 中文@.长密码 ",
        ]

        for password in passwords {
            #expect(NetworkCredentialPolicy.password(password) == password)
            #expect(Array(NetworkCredentialPolicy.password(password).utf8) == Array(password.utf8))
        }
    }

    @Test("Usernames retain normalized form")
    func usernameTrimsAccidentalWhitespace() {
        #expect(NetworkCredentialPolicy.username("  test-user\n") == "test-user")
    }

    @Test("Lookup failures remain distinct from missing credentials")
    func lookupFailuresRemainDistinct() {
        #expect(
            NetworkCredentialPolicy.resolveForConnector(.temporarilyUnavailable(-25308))
                == .temporarilyUnavailable(-25308)
        )
        #expect(NetworkCredentialPolicy.resolveForConnector(.failed(-34018)) == .failed(-34018))
        #expect(NetworkCredentialPolicy.resolveForConnector(.notFound) == .ready(""))
        #expect(NetworkCredentialPolicy.resolveForConnector(.found(" saved ")) == .ready(" saved "))
    }

    @Test("Replacement waits for successful login and authenticated browsing")
    func replacementRequiresCompleteValidation() {
        let candidate = " new password "

        #expect(NetworkCredentialPolicy.validatedReplacement(
            candidate: candidate,
            loginSucceeded: false,
            browserReady: false
        ) == nil)
        #expect(NetworkCredentialPolicy.validatedReplacement(
            candidate: candidate,
            loginSucceeded: true,
            browserReady: false
        ) == nil)
        #expect(NetworkCredentialPolicy.validatedReplacement(
            candidate: nil,
            loginSucceeded: true,
            browserReady: true
        ) == nil)
        #expect(NetworkCredentialPolicy.validatedReplacement(
            candidate: candidate,
            loginSucceeded: true,
            browserReady: true
        ) == candidate)
    }

    @Test("Unavailable connector retries are coalesced without becoming permanent")
    func unavailableConnectorRetryIsBounded() {
        let capturedAt = Date(timeIntervalSince1970: 1_000)

        #expect(NetworkCredentialPolicy.shouldReuseUnavailableConnector(
            capturedAt: capturedAt,
            now: capturedAt.addingTimeInterval(4.999)
        ))
        #expect(!NetworkCredentialPolicy.shouldReuseUnavailableConnector(
            capturedAt: capturedAt,
            now: capturedAt.addingTimeInterval(5)
        ))
    }

    @Test("Credential challenge permits exact match and same-host http:80 to https:443 upgrade only")
    func allowsCredentialChallengeRestrictsHostAndSchemeUpgrades() {
        let http80 = NetworkEndpointIdentity(scheme: "http", host: "nas.local", port: 80)
        let https443 = NetworkEndpointIdentity(scheme: "https", host: "nas.local", port: 443)
        let https8443 = NetworkEndpointIdentity(scheme: "https", host: "nas.local", port: 8443)
        let otherHost = NetworkEndpointIdentity(scheme: "https", host: "other.local", port: 443)

        #expect(NetworkCredentialPolicy.allowsCredentialChallenge(from: nil, to: otherHost))
        #expect(NetworkCredentialPolicy.allowsCredentialChallenge(from: http80, to: http80))
        #expect(NetworkCredentialPolicy.allowsCredentialChallenge(from: http80, to: https443))
        #expect(!NetworkCredentialPolicy.allowsCredentialChallenge(from: https443, to: http80))
        #expect(!NetworkCredentialPolicy.allowsCredentialChallenge(from: http80, to: https8443))
        #expect(!NetworkCredentialPolicy.allowsCredentialChallenge(from: http80, to: otherHost))
        #expect(!NetworkCredentialPolicy.allowsCredentialChallenge(from: http80, to: nil))
        #expect(NetworkCredentialPolicy.allowsCredentialChallenge(
            from: http80,
            scheme: "https",
            host: "nas.local",
            port: nil
        ))
    }
}
