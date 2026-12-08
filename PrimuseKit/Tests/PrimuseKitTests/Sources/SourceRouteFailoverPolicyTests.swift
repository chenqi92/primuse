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
}
