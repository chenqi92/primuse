import Foundation
import Testing
@testable import PrimuseKit

@Suite("Similar artists preferences and policy")
struct SimilarArtistsPolicyTests {
    @Test("Opt-in preference defaults to OFF and persists updates")
    func optInDefaultsToOff() throws {
        let suite = "SimilarArtistsPolicyTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(SimilarArtistsPreferences.defaultEnabled == false)
        #expect(SimilarArtistsPreferences.isEnabled(defaults: defaults) == false)

        SimilarArtistsPreferences.setEnabled(true, defaults: defaults)
        #expect(SimilarArtistsPreferences.isEnabled(defaults: defaults) == true)

        SimilarArtistsPreferences.setEnabled(false, defaults: defaults)
        #expect(SimilarArtistsPreferences.isEnabled(defaults: defaults) == false)
    }

    @Test("Network conditions enforce opt-in, Offline Mode, no network, and Low Data Mode without gating cellular")
    func networkConditionsGateRemoteLookups() {
        #expect(SimilarArtistsNetworkConditions(
            isFeatureEnabled: false,
            isOfflineMode: false,
            allowsAutomaticInternetRequests: true,
            isConstrained: false
        ).allowsRemoteLookup == false)

        #expect(SimilarArtistsNetworkConditions(
            isFeatureEnabled: true,
            isOfflineMode: true,
            allowsAutomaticInternetRequests: true,
            isConstrained: false
        ).allowsRemoteLookup == false)

        #expect(SimilarArtistsNetworkConditions(
            isFeatureEnabled: true,
            isOfflineMode: false,
            allowsAutomaticInternetRequests: false,
            isConstrained: false
        ).allowsRemoteLookup == false)

        #expect(SimilarArtistsNetworkConditions(
            isFeatureEnabled: true,
            isOfflineMode: false,
            allowsAutomaticInternetRequests: true,
            isConstrained: true
        ).allowsRemoteLookup == false)

        #expect(SimilarArtistsNetworkConditions(
            isFeatureEnabled: true,
            isOfflineMode: false,
            allowsAutomaticInternetRequests: true,
            isConstrained: false
        ).allowsRemoteLookup == true)
    }

}
