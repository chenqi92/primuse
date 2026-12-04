import Foundation
import Testing
@testable import PrimuseKit

struct PalveniConnectTunnelPolicyTests {
    @Test func pathStatusOnlyExistsWhileATunnelIsOpen() {
        #expect(PalveniConnectPathStatus.resolve(tunnelOpen: false, isRelay: false, relayAllowed: true) == nil)
        #expect(PalveniConnectPathStatus.resolve(tunnelOpen: true, isRelay: false, relayAllowed: nil) == .direct)
        #expect(PalveniConnectPathStatus.resolve(tunnelOpen: true, isRelay: true, relayAllowed: true) == .relayed)
        #expect(PalveniConnectPathStatus.resolve(tunnelOpen: true, isRelay: true, relayAllowed: nil) == .relayed)
        #expect(PalveniConnectPathStatus.resolve(tunnelOpen: true, isRelay: nil, relayAllowed: nil) == .negotiating)
    }

    @Test func aRelayWithoutAllowanceIsWaitingForADirectPathNotAFailure() {
        let status = PalveniConnectPathStatus.resolve(tunnelOpen: true, isRelay: true, relayAllowed: false)
        #expect(status == .waitingForDirect)
        #expect(status?.localizationKey == "palveni_connect_path_waiting_direct")
        #expect(PalveniConnectFailure.refused(code: "direct_path_required").messageKey
                == "palveni_connect_error_direct_unavailable")
    }

    @Test func tunnelFailuresLookLikeNetworkFailuresToTheRouters() {
        let failures: [PalveniConnectFailure] = [
            .notFound, .forbidden, .refused(code: "service_not_granted"), .refused(code: "direct_path_required"),
            .network, .timeout, .invalid, .server(status: 502),
        ]
        for failure in failures {
            #expect(SourceNetworkFailurePolicy.isNetworkFailure(URLError(failure.urlErrorCode)))
        }
        #expect(PalveniConnectFailure.timeout.urlErrorCode == .timedOut)
        #expect(PalveniConnectFailure.network.urlErrorCode == .cannotConnectToHost)
    }

    @Test func eachRefusalCodeHasItsOwnExplanation() {
        #expect(PalveniConnectFailure.refused(code: "service_not_granted").messageKey
            == "palveni_connect_error_service_not_granted")
        #expect(PalveniConnectFailure.refused(code: "not_certified").messageKey == "palveni_connect_error_not_certified")
        #expect(PalveniConnectFailure.refused(code: "something_new").messageKey == "palveni_connect_error_refused")
        #expect(PalveniConnectFailure.signedOut.messageKey == "palveni_connect_error_signed_out")
    }

    @Test func routeUnavailableErrorsAreTheRouteErrorsOnly() {
        #expect(PalveniConnectRouteError.isRouteUnavailable(PalveniConnectRouteError.notSignedIn))
        #expect(PalveniConnectRouteError.isRouteUnavailable(PalveniConnectRouteError.portProviderMissing))
        #expect(!PalveniConnectRouteError.isRouteUnavailable(URLError(.cannotConnectToHost)))
        #expect(!PalveniConnectRouteError.isRouteUnavailable(CancellationError()))
    }

    @Test func tunnelsCloseAfterTheGraceUnlessMusicIsPlaying() {
        let backgrounded = Date(timeIntervalSince1970: 1_000)
        let grace = PalveniConnectTunnelIdlePolicy.suspendingPlatformGrace
        #expect(!PalveniConnectTunnelIdlePolicy.shouldCloseTunnels(
            backgroundedAt: nil, now: backgrounded.addingTimeInterval(3_600), grace: grace, isPlaybackActive: false
        ))
        #expect(!PalveniConnectTunnelIdlePolicy.shouldCloseTunnels(
            backgroundedAt: backgrounded, now: backgrounded.addingTimeInterval(grace - 1), grace: grace,
            isPlaybackActive: false
        ))
        #expect(PalveniConnectTunnelIdlePolicy.shouldCloseTunnels(
            backgroundedAt: backgrounded, now: backgrounded.addingTimeInterval(grace), grace: grace,
            isPlaybackActive: false
        ))
        #expect(!PalveniConnectTunnelIdlePolicy.shouldCloseTunnels(
            backgroundedAt: backgrounded, now: backgrounded.addingTimeInterval(3_600), grace: grace,
            isPlaybackActive: true
        ))
        #expect(PalveniConnectTunnelIdlePolicy.desktopGrace > PalveniConnectTunnelIdlePolicy.suspendingPlatformGrace)
    }
}
