import Foundation
import Testing
@testable import PrimuseKit

@Suite("Rejected refresh token falls back to the synced pair")
struct CloudTokenSyncedFallbackPolicyTests {
    @Test("Nothing to try without a different refresh token")
    func noFallbackWithoutDifferentRefresh() {
        #expect(CloudTokenSyncedFallbackPolicy.action(
            rejectedAccessToken: "a1", rejectedRefreshToken: "r1",
            syncedAccessToken: "a2", syncedRefreshToken: nil
        ) == .none)
        #expect(CloudTokenSyncedFallbackPolicy.action(
            rejectedAccessToken: "a1", rejectedRefreshToken: "r1",
            syncedAccessToken: "a2", syncedRefreshToken: " r1 "
        ) == .none)
        #expect(CloudTokenSyncedFallbackPolicy.action(
            rejectedAccessToken: "a1", rejectedRefreshToken: "r1",
            syncedAccessToken: nil, syncedRefreshToken: "   "
        ) == .none)
    }

    @Test("A different access token is adopted without spending the refresh token")
    func adoptsDifferentAccessToken() {
        #expect(CloudTokenSyncedFallbackPolicy.action(
            rejectedAccessToken: "a1", rejectedRefreshToken: "r1",
            syncedAccessToken: "a2", syncedRefreshToken: "r2"
        ) == .adopt)
    }

    @Test("Only a new refresh token means one more refresh")
    func refreshesWithSyncedRefreshToken() {
        #expect(CloudTokenSyncedFallbackPolicy.action(
            rejectedAccessToken: "a1", rejectedRefreshToken: "r1",
            syncedAccessToken: nil, syncedRefreshToken: "r2"
        ) == .refresh)
        #expect(CloudTokenSyncedFallbackPolicy.action(
            rejectedAccessToken: "a1", rejectedRefreshToken: "r1",
            syncedAccessToken: "a1", syncedRefreshToken: "r2"
        ) == .refresh)
        #expect(CloudTokenSyncedFallbackPolicy.action(
            rejectedAccessToken: "a1", rejectedRefreshToken: nil,
            syncedAccessToken: "", syncedRefreshToken: "r2"
        ) == .refresh)
    }
}
