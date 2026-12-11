import Foundation
import Testing
@testable import PrimuseKit

@Suite("Source route failover policy")
struct SourceRouteFailoverPolicyTests {
    @Test func gatewayStatusCodesAreClassifiedAsOriginFailures() {
        for status in [502, 503, 504, 520, 521, 522, 523, 524, 525, 526] {
            #expect(SourceRouteFailoverPolicy.isGatewayOrOriginFailure(statusCode: status))
        }
        for status in [200, 401, 403, 404, 429, 500] {
            #expect(!SourceRouteFailoverPolicy.isGatewayOrOriginFailure(statusCode: status))
        }
    }

    @Test func handshakeFailoverAllowsTransportStallGatewayAndConnectionFailuresExceptCancellation() {
        #expect(SourceRouteFailoverPolicy.isHandshakeFailoverError(
            isCancelled: false, isTransportFailure: false, isStalledHandshake: false, httpStatusCode: 522, isConnectionFailed: false
        ))
        #expect(SourceRouteFailoverPolicy.isHandshakeFailoverError(
            isCancelled: false, isTransportFailure: false, isStalledHandshake: true, httpStatusCode: nil, isConnectionFailed: false
        ))
        #expect(SourceRouteFailoverPolicy.isHandshakeFailoverError(
            isCancelled: false, isTransportFailure: false, isStalledHandshake: false, httpStatusCode: nil, isConnectionFailed: true
        ))
        #expect(!SourceRouteFailoverPolicy.isHandshakeFailoverError(
            isCancelled: false, isTransportFailure: false, isStalledHandshake: false, httpStatusCode: 401, isConnectionFailed: false
        ))
        #expect(!SourceRouteFailoverPolicy.isHandshakeFailoverError(
            isCancelled: true, isTransportFailure: true, isStalledHandshake: true, httpStatusCode: 502, isConnectionFailed: true
        ))
    }

    @Test func orderAfterDirectProbeRacePromotesUnprobeableTunnelWhenAllDirectProbesFail() {
        let kinds: [SourceConnectionCandidateKind] = [
            .localAddress, .publicAddress, .alternative(UUID()), .alternative(UUID()), .palveniConnect,
        ]
        let promoted = SourceRouteFailoverPolicy.orderAfterDirectProbeRace(
            baseline: [0, 1, 2, 3, 4],
            skipsProbe: { kinds[$0].skipsTCPReachabilityProbe },
            winner: nil,
            probedIndices: [0, 1, 2, 3]
        )
        #expect(promoted == [4, 0, 1, 2, 3])

        let winnerFirst = SourceRouteFailoverPolicy.orderAfterDirectProbeRace(
            baseline: [0, 1, 2, 3, 4],
            skipsProbe: { kinds[$0].skipsTCPReachabilityProbe },
            winner: 2,
            probedIndices: [0, 1, 2, 3]
        )
        #expect(winnerFirst == [2, 0, 1, 3, 4])
    }

    @Test func unverifiedLocalServiceMismatchFailsOverOnNonTargetDeviceAndCaptivePortalButStopsOnAuthAndTrust() {
        for status in [400, 404, 405, 500, 501, 502, 503, 504, 522] {
            #expect(SourceRouteFailoverPolicy.isUnverifiedLocalServiceMismatch(HTTPResponseFailure(statusCode: status)))
        }
        #expect(SourceRouteFailoverPolicy.isUnverifiedLocalServiceMismatch(
            DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "router HTML login page"))
        ))
        #expect(SourceRouteFailoverPolicy.isUnverifiedLocalServiceMismatch(URLError(.cannotParseResponse)))
        #expect(SourceRouteFailoverPolicy.isUnverifiedLocalServiceMismatch(URLError(.badServerResponse)))

        for status in [200, 204, 401, 403, 407, 429] {
            #expect(!SourceRouteFailoverPolicy.isUnverifiedLocalServiceMismatch(HTTPResponseFailure(statusCode: status)))
        }
        #expect(!SourceRouteFailoverPolicy.isUnverifiedLocalServiceMismatch(StreamResolveError.authFailed))
        #expect(!SourceRouteFailoverPolicy.isUnverifiedLocalServiceMismatch(URLError(.serverCertificateUntrusted)))
        #expect(!SourceRouteFailoverPolicy.isUnverifiedLocalServiceMismatch(URLError(.userAuthenticationRequired)))
        #expect(!SourceRouteFailoverPolicy.isUnverifiedLocalServiceMismatch(URLError(.cancelled)))
        #expect(!SourceRouteFailoverPolicy.isUnverifiedLocalServiceMismatch(CancellationError()))
    }

    @Test func anchoredTunnelAllowsOneAuthVerificationWhenUnprovenLocalHitsSameSubnetAuthDevice() {
        for status in [401, 403] {
            #expect(SourceRouteFailoverPolicy.isUnverifiedLocalServiceMismatch(
                HTTPResponseFailure(statusCode: status),
                hasAnchoredTunnelRoute: true
            ))
            #expect(SourceRouteFailoverPolicy.isUnverifiedLocalServiceMismatch(
                StreamResolveError.badServerResponse(status),
                hasAnchoredTunnelRoute: true
            ))
        }
        #expect(SourceRouteFailoverPolicy.isUnverifiedLocalServiceMismatch(
            StreamResolveError.authFailed,
            hasAnchoredTunnelRoute: true
        ))
        #expect(SourceRouteFailoverPolicy.isUnverifiedLocalServiceMismatch(
            URLError(.userAuthenticationRequired),
            hasAnchoredTunnelRoute: true
        ))

        // Proxy auth, rate limits, 2FA, missing local credentials, TLS trust and cancellation must still stop immediately.
        for status in [200, 407, 429] {
            #expect(!SourceRouteFailoverPolicy.isUnverifiedLocalServiceMismatch(
                HTTPResponseFailure(statusCode: status),
                hasAnchoredTunnelRoute: true
            ))
        }
        #expect(!SourceRouteFailoverPolicy.isUnverifiedLocalServiceMismatch(
            HTTPResponseFailure(statusCode: 403, isRateLimited: true),
            hasAnchoredTunnelRoute: true
        ))
        #expect(!SourceRouteFailoverPolicy.isUnverifiedLocalServiceMismatch(
            StreamResolveError.needs2FA,
            hasAnchoredTunnelRoute: true
        ))
        #expect(!SourceRouteFailoverPolicy.isUnverifiedLocalServiceMismatch(
            StreamResolveError.missingCredential,
            hasAnchoredTunnelRoute: true
        ))
        #expect(!SourceRouteFailoverPolicy.isUnverifiedLocalServiceMismatch(
            URLError(.serverCertificateUntrusted),
            hasAnchoredTunnelRoute: true
        ))
    }
}
