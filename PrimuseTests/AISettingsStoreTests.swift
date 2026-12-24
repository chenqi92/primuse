#if os(iOS)
import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

final class AISettingsStoreTests: XCTestCase {
    private func client(_ availability: AIProviderRuntimeAvailability) -> AppleIntelligenceClient {
        AppleIntelligenceClient(availability: { _ in availability }, generate: { _, _, _, _ in
            XCTFail("Checking model eligibility must not send a prompt")
            return ""
        })
    }

    @MainActor
    func testAutomaticServiceUsesLocalEligibilityAndNeverConfersConsent() async throws {
        let suite = "AIServiceTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AISettingsStore(defaults: defaults, syncsThroughICloud: false)
        let service = MusicIntelligenceService(settingsStore: store)
        XCTAssertTrue(store.servicePreferences.automatic)
        for state in [AIProviderRuntimeAvailability.available, .unavailable(.modelNotReady)] {
            await store.refreshAppleAvailability(using: client(state))
            XCTAssertFalse(store.prefersPrimuseAI)
            XCTAssertEqual(service.routedProviders(for: .semanticSearch).map(\.backend), [.appleOnDevice])
        }
        await store.refreshAppleAvailability(using: client(.unavailable(.unsupportedDevice)))
        XCTAssertTrue(store.prefersPrimuseAI)
        XCTAssertFalse(store.hasBuiltInAIConsent)
        XCTAssertFalse(service.canRefreshBuiltInQuota)
        XCTAssertFalse(service.isTagCleanupAvailable)
        XCTAssertTrue(service.routedProviders(for: .recommendations).isEmpty)
        await store.refreshAppleAvailability(using: client(.available))
        XCTAssertFalse(store.prefersPrimuseAI)
        XCTAssertFalse(store.hasExplicitRemoteConsent)
    }

    @MainActor
    func testDeletionClearsOnlyPrimuseRoutesAndAddingRequiresNewConsent() async throws {
        let suite = "AIServiceTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AISettingsStore(defaults: defaults, syncsThroughICloud: false)
        let service = MusicIntelligenceService(settingsStore: store)
        let editor = AISettingsEditorModel()
        await editor.load(using: service)
        let apple = try XCTUnwrap(editor.appleProvider)
        try service.acceptBuiltInAIConsent()
        editor.setRoute(.builtIn, for: .tagCleanup)
        editor.route(.lyricsTranslation, to: apple, model: "")
        editor.chooseDefaultEngine(.builtIn)
        await editor.save(using: service)
        XCTAssertTrue(store.prefersPrimuseAI)
        editor.setPrimuseAI(.removed)
        await editor.save(using: service)
        let restored = AISettingsStore(defaults: defaults, syncsThroughICloud: false)
        XCTAssertEqual(restored.servicePreferences.primuseAI, .removed)
        XCTAssertFalse(restored.hasBuiltInAIConsent)
        XCTAssertNil(restored.providerSet.route(for: .tagCleanup))
        XCTAssertEqual(restored.providerSet.route(for: .lyricsTranslation)?.providerID, apple.id)
        await restored.refreshAppleAvailability(using: client(.unavailable(.unsupportedDevice)))
        XCTAssertFalse(restored.prefersPrimuseAI)
        editor.addPrimuseAI { XCTFail("Cancelling must leave the service removed") }
        XCTAssertNotNil(editor.pendingBuiltInConsent)
        editor.pendingBuiltInConsent = nil
        XCTAssertEqual(editor.servicePreferences.primuseAI, .removed)
        var shown = false
        editor.addPrimuseAI { shown = true }
        let request = try XCTUnwrap(editor.pendingBuiltInConsent)
        try service.setListeningContextConsent(true)
        try service.acceptBuiltInAIConsent()
        request.onAgree()
        await editor.save(using: service)
        XCTAssertTrue(shown)
        XCTAssertTrue(store.primuseAIEnabled)
        XCTAssertTrue(store.hasBuiltInAIConsent)
        XCTAssertTrue(store.servicePreferences.primuseListeningConsent)
        XCTAssertFalse(store.hasExplicitListeningContextConsent)
        XCTAssertFalse(store.hasExplicitRemoteConsent)
        editor.primuseRelayBinding.wrappedValue = false
        await editor.save(using: service)
        XCTAssertFalse(store.primuseAIEnabled)
        XCTAssertFalse(service.canRefreshBuiltInQuota)
        XCTAssertFalse(store.prefersPrimuseAI)
    }

    @MainActor
    func testManualAppleChoiceSurvivesUnsupportedDeviceAndLocalListeningStaysLocal() async throws {
        let suite = "AIServiceTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AISettingsStore(defaults: defaults, syncsThroughICloud: false)
        let service = MusicIntelligenceService(settingsStore: store)
        let editor = AISettingsEditorModel()
        await editor.load(using: service)
        let apple = try XCTUnwrap(editor.appleProvider)
        editor.chooseDefaultEngine(.provider(apple.id))
        editor.draftConfiguration.allowsPrivateCloudComputeFallback = true
        editor.recommendationsBinding.wrappedValue = true
        await editor.save(using: service)
        await store.refreshAppleAvailability(using: client(.unavailable(.unsupportedDevice)))
        XCTAssertFalse(store.prefersPrimuseAI)
        XCTAssertFalse(store.hasExplicitListeningContextConsent)
        XCTAssertTrue(service.isPersonalizedRecommendationsConfigured)
        let local = try XCTUnwrap(service.routedProviders(for: .recommendations).first)
        XCTAssertEqual(local.backend, .appleOnDevice)
        XCTAssertFalse(local.allowsPrivateCloudComputeFallback)
        XCTAssertTrue(store.providerSet.primaryProvider.allowsPrivateCloudComputeFallback)
        editor.chooseAutomatic()
        await editor.save(using: service)
        XCTAssertTrue(store.prefersPrimuseAI)
        XCTAssertFalse(service.isPersonalizedRecommendationsConfigured)
    }

    @MainActor
    func testUpgradeReevaluatesAppleOnlyDefaultWithoutOverwritingExplicitRoutes() async throws {
        let suite = "AIServiceTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = AISettingsStore(defaults: defaults, syncsThroughICloud: false)
        var set = old.providerSet
        set.setRoute(.provider(id: set.primaryProviderID, model: ""), for: .lyricsTranslation)
        old.recordBuiltInAIConsent()
        try old.save(providerSet: set, semanticSearchEnabled: true, recommendationsEnabled: true,
                     hasExplicitRemoteConsent: true, hasExplicitListeningContextConsent: true)
        let data = try XCTUnwrap(defaults.data(forKey: AISettingsStore.storageKey))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "servicePreferences")
        defaults.set(try JSONSerialization.data(withJSONObject: json), forKey: AISettingsStore.storageKey)

        let store = AISettingsStore(defaults: defaults, syncsThroughICloud: false)
        let service = MusicIntelligenceService(settingsStore: store)
        await store.refreshAppleAvailability(using: client(.unavailable(.unsupportedDevice)))
        XCTAssertTrue(store.prefersPrimuseAI)
        XCTAssertTrue(store.servicePreferences.primuseListeningConsent)
        XCTAssertTrue(service.isBuiltInAIActive)
        XCTAssertTrue(service.routedProviders(for: .recommendations).isEmpty)
        XCTAssertEqual(service.routedProviders(for: .lyricsTranslation).first?.backend, .appleOnDevice)
        await store.refreshAppleAvailability(using: client(.available))
        XCTAssertFalse(store.prefersPrimuseAI)
        XCTAssertEqual(service.routedProviders(for: .recommendations).first?.backend, .appleOnDevice)
        XCTAssertEqual(service.canRefreshBuiltInQuota, PrimuseAIRelayClient.isSupportedOnCurrentDevice)
    }

    @MainActor
    func testPrimuseListeningPermissionDoesNotAuthorizeOtherServices() async throws {
        let suite = "AIServiceTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AISettingsStore(defaults: defaults, syncsThroughICloud: false)
        let remote = AIProviderPreset.anthropic.applying(to: .init(isEnabled: true))
        try store.save(providerSet: .init(providers: [remote]), semanticSearchEnabled: true,
                       recommendationsEnabled: true, hasExplicitRemoteConsent: true)
        let service = MusicIntelligenceService(settingsStore: store)
        try service.acceptBuiltInAIConsent()
        try service.setListeningContextConsent(true)
        XCTAssertFalse(store.prefersPrimuseAI)
        XCTAssertTrue(store.servicePreferences.primuseListeningConsent)
        XCTAssertFalse(store.hasExplicitListeningContextConsent)
        XCTAssertFalse(service.canUseRecommendationContext)
        XCTAssertTrue(service.routedProviders(for: .recommendations).isEmpty)
        XCTAssertEqual(service.routedProviders(for: .semanticSearch).first?.id, remote.id)
        service.withdrawBuiltInAIConsent()
        XCTAssertTrue(store.hasExplicitRemoteConsent)
        XCTAssertFalse(store.hasBuiltInAIConsent)
    }

    @MainActor
    func testServiceSettingsSearchAndRecommendationPermissionDestinations() {
        XCTAssertTrue(SettingsCatalog.search("苹果智能").contains { $0.id == "intelligence.apple" })
        XCTAssertEqual(SettingsCatalog.byID["intelligence.primusePrivacy"]?.anchorID, "intelligence.privacy")
        XCTAssertEqual(SettingsCatalog.byID["intelligence.quota"]?.anchorID, "intelligence.quota")
        let editor = AISettingsEditorModel()
        let remote = editor.selectedProviderID
        XCTAssertEqual(editor.serviceNeedingListeningConsent, .provider(remote))
        editor.chooseDefaultEngine(.builtIn)
        XCTAssertEqual(editor.serviceNeedingListeningConsent, .builtIn)
        editor.primuseListeningBinding.wrappedValue = true
        XCTAssertNil(editor.serviceNeedingListeningConsent)
        editor.setRoute(.provider(id: remote, model: ""), for: .recommendations)
        XCTAssertEqual(editor.serviceNeedingListeningConsent, .provider(remote))
    }

    @MainActor
    func testServiceLabelsShortenOnlyPresentation() {
        let editor = AISettingsEditorModel()
        editor.draftConfiguration.displayName = "Provider with an exceptionally long name"
        editor.draftConfiguration.generationModel = "example-generation-model-2026"
        let chosen = "specialized-reasoning-model-2027"
        editor.route(.tagCleanup, to: editor.draftConfiguration, model: chosen)
        XCTAssertLessThanOrEqual(editor.defaultEngineTitle.count, 15)
        XCTAssertLessThanOrEqual(editor.routeTitle(for: .tagCleanup).count, 22)
        XCTAssertEqual(editor.draftProviderSet.routedProviders(for: .tagCleanup).first?.generationModel, chosen)
    }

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

    /// 智能功能页把切换服务的菜单放在导航栏里。导航栏先给按钮算尺寸，那时外层的环境还没传到：什么都不给也要排得出来。
    @MainActor
    func testServiceMenuIsSizedBeforeAnyEnvironmentArrives() async throws {
        let suite = "AIServiceTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = MusicIntelligenceService(settingsStore: AISettingsStore(defaults: defaults, syncsThroughICloud: false))
        let editor = AISettingsEditorModel()
        await editor.load(using: service)
        let bar = UIHostingController(rootView: VStack {
            AIServiceMenu(intelligence: service, editor: editor, selection: .builtIn, choose: { _ in })
        })
        XCTAssertGreaterThan(bar.sizeThatFits(in: CGSize(width: 320, height: 480)).height, 0)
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
