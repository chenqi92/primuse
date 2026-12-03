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

    @Test("Network conditions enforce opt-in, offline, Low Data Mode, and Wi-Fi-only cellular gating")
    func networkConditionsGateRemoteLookups() {
        #expect(SimilarArtistsNetworkConditions(
            isFeatureEnabled: false,
            allowsAutomaticInternetRequests: true,
            isConstrained: false,
            isMeteredNetwork: false,
            wifiOnlyOnCellular: true
        ).allowsRemoteLookup == false)

        #expect(SimilarArtistsNetworkConditions(
            isFeatureEnabled: true,
            allowsAutomaticInternetRequests: false,
            isConstrained: false,
            isMeteredNetwork: false,
            wifiOnlyOnCellular: false
        ).allowsRemoteLookup == false)

        #expect(SimilarArtistsNetworkConditions(
            isFeatureEnabled: true,
            allowsAutomaticInternetRequests: true,
            isConstrained: true,
            isMeteredNetwork: false,
            wifiOnlyOnCellular: false
        ).allowsRemoteLookup == false)

        #expect(SimilarArtistsNetworkConditions(
            isFeatureEnabled: true,
            allowsAutomaticInternetRequests: true,
            isConstrained: false,
            isMeteredNetwork: true,
            wifiOnlyOnCellular: true
        ).allowsRemoteLookup == false)

        #expect(SimilarArtistsNetworkConditions(
            isFeatureEnabled: true,
            allowsAutomaticInternetRequests: true,
            isConstrained: false,
            isMeteredNetwork: true,
            wifiOnlyOnCellular: false
        ).allowsRemoteLookup == true)

        #expect(SimilarArtistsNetworkConditions(
            isFeatureEnabled: true,
            allowsAutomaticInternetRequests: true,
            isConstrained: false,
            isMeteredNetwork: false,
            wifiOnlyOnCellular: true
        ).allowsRemoteLookup == true)
    }

    @Test("Candidate lookup IDs cap at 50, exclude self and placeholders, and deduplicate folded variants")
    func boundedCandidateLookupIDs() {
        let raw = ["Radiohead", "  Björk  ", "bjork", "Various Artists", "Unknown Artist", "Portishead"]
        let ids = SimilarArtistsPolicy.boundedCandidateLookupIDs(
            from: raw,
            excludingArtistName: "radiohead"
        )
        #expect(ids == [
            LibraryGroupingReference.hashID(ArtistIdentityPolicy.groupingKey("Björk")),
            LibraryGroupingReference.hashID(ArtistIdentityPolicy.groupingKey("Portishead")),
        ])

        let oversized = (1...80).map { "Artist \($0)" }
        let capped = SimilarArtistsPolicy.boundedCandidateLookupIDs(from: oversized)
        #expect(capped.count == 50)
        #expect(capped.last == LibraryGroupingReference.hashID(ArtistIdentityPolicy.groupingKey("Artist 50")))
    }
}
