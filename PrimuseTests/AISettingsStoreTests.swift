#if os(iOS)
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

final class AISettingsStoreTests: XCTestCase {
    @MainActor
    func testFreshSettingsLeaveBuiltInAIAndSendingOff() throws {
        let defaults = try XCTUnwrap(UserDefaults(
            suiteName: "PrimuseAIRelayClientTests.\(UUID().uuidString)"
        ))

        let settings = AISettingsStore(defaults: defaults, syncsThroughICloud: false)

        XCTAssertFalse(settings.primuseRelayEnabled)
        XCTAssertFalse(settings.semanticSearchEnabled)
        XCTAssertFalse(settings.recommendationsEnabled)
        XCTAssertFalse(settings.hasExplicitRemoteConsent)
        XCTAssertFalse(settings.hasExplicitListeningContextConsent)
        XCTAssertFalse(settings.hasBuiltInAIConsent)
    }

    @MainActor
    func testBuiltInAIConsentIsKeptApartFromSavedSettingsAndCanBeWithdrawn() throws {
        let defaults = try XCTUnwrap(UserDefaults(
            suiteName: "PrimuseAIRelayClientTests.\(UUID().uuidString)"
        ))
        let settings = AISettingsStore(defaults: defaults, syncsThroughICloud: false)
        try settings.save(
            providerSet: settings.providerSet,
            primuseRelayEnabled: true,
            semanticSearchEnabled: false,
            hasExplicitRemoteConsent: true
        )
        XCTAssertFalse(settings.hasBuiltInAIConsent)

        let revision = settings.revision
        settings.recordBuiltInAIConsent()
        XCTAssertTrue(settings.hasBuiltInAIConsent)
        XCTAssertGreaterThan(settings.revision, revision)

        // Saving the whole settings blob again does not write the consent back.
        try settings.save(
            providerSet: settings.providerSet,
            primuseRelayEnabled: true,
            semanticSearchEnabled: true,
            hasExplicitRemoteConsent: true
        )
        let reloaded = AISettingsStore(defaults: defaults, syncsThroughICloud: false)
        XCTAssertTrue(reloaded.hasBuiltInAIConsent)

        reloaded.withdrawBuiltInAIConsent()
        XCTAssertFalse(reloaded.hasBuiltInAIConsent)
        XCTAssertTrue(reloaded.primuseRelayEnabled)
        XCTAssertFalse(AISettingsStore(defaults: defaults, syncsThroughICloud: false).hasBuiltInAIConsent)
    }

    @MainActor
    func testVersionFourSettingsDoNotOptInToNewRelayDuringMigration() throws {
        struct LegacySettingsV4: Codable {
            var schemaVersion: Int
            var providerSet: AIRemoteProviderSet
            var semanticSearchEnabled: Bool
            var recommendationsEnabled: Bool
            var audioTranscriptionEnabled: Bool
            var hasExplicitRemoteConsent: Bool
            var hasExplicitListeningContextConsent: Bool
            var hasExplicitAudioUploadConsent: Bool
        }
        let defaults = try XCTUnwrap(UserDefaults(
            suiteName: "PrimuseAIRelayClientTests.\(UUID().uuidString)"
        ))
        defaults.set(
            try JSONEncoder().encode(LegacySettingsV4(
                schemaVersion: 4,
                providerSet: AIRemoteProviderSet(),
                semanticSearchEnabled: true,
                recommendationsEnabled: true,
                audioTranscriptionEnabled: false,
                hasExplicitRemoteConsent: true,
                hasExplicitListeningContextConsent: true,
                hasExplicitAudioUploadConsent: false
            )),
            forKey: AISettingsStore.storageKey
        )

        let migrated = AISettingsStore(defaults: defaults, syncsThroughICloud: false)

        XCTAssertFalse(migrated.primuseRelayEnabled)
        XCTAssertTrue(migrated.semanticSearchEnabled)
        XCTAssertTrue(migrated.recommendationsEnabled)
        XCTAssertTrue(migrated.hasExplicitRemoteConsent)
        XCTAssertTrue(migrated.hasExplicitListeningContextConsent)
    }

    @MainActor
    func testExplicitRelayChoicePersistsInVersionFiveSettings() throws {
        let defaults = try XCTUnwrap(UserDefaults(
            suiteName: "PrimuseAIRelayClientTests.\(UUID().uuidString)"
        ))
        let settings = AISettingsStore(defaults: defaults, syncsThroughICloud: false)

        try settings.save(
            providerSet: settings.providerSet,
            primuseRelayEnabled: true,
            semanticSearchEnabled: true,
            recommendationsEnabled: true,
            hasExplicitRemoteConsent: true,
            hasExplicitListeningContextConsent: true
        )
        let reloaded = AISettingsStore(defaults: defaults, syncsThroughICloud: false)

        XCTAssertTrue(reloaded.primuseRelayEnabled)
        XCTAssertTrue(reloaded.semanticSearchEnabled)
        XCTAssertTrue(reloaded.recommendationsEnabled)
        XCTAssertTrue(reloaded.hasExplicitRemoteConsent)
        XCTAssertTrue(reloaded.hasExplicitListeningContextConsent)
    }
}
#endif
