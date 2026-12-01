import Foundation
import Testing
@testable import PrimuseKit

@Suite("SpokenWordAudioEffectsPolicy & Preferences")
struct SpokenWordAudioEffectsPolicyTests {
    @Test func globalSmartSpeedLevelNormalizesOffDefaultToStandardWhenEnabled() {
        #expect(SpokenWordAudioEffectsPolicy.globalSmartSpeedLevel(enabled: false, preferredLevel: .strong) == .off)
        #expect(SpokenWordAudioEffectsPolicy.globalSmartSpeedLevel(enabled: true, preferredLevel: .off) == .standard)
        #expect(SpokenWordAudioEffectsPolicy.globalSmartSpeedLevel(enabled: true, preferredLevel: .mild) == .mild)
        #expect(SpokenWordAudioEffectsPolicy.globalSmartSpeedLevel(enabled: true, preferredLevel: .strong) == .strong)
    }

    @Test func perItemOverridesApplyToSpokenWordPodcastAndRadioOnly() {
        let override = SpokenWordAudioEffectsOverride(smartSpeedLevel: .strong, voiceBoostEnabled: true)

        #expect(
            SpokenWordAudioEffectsPolicy.effectiveSmartSpeedLevel(
                space: .podcast, override: override, globalLevel: .off
            ) == .strong
        )
        #expect(
            SpokenWordAudioEffectsPolicy.effectiveSmartSpeedLevel(
                space: .spokenWord, override: SpokenWordAudioEffectsOverride(smartSpeedLevel: .off), globalLevel: .standard
            ) == .off
        )
        #expect(
            SpokenWordAudioEffectsPolicy.effectiveSmartSpeedLevel(
                space: .radio, override: override, globalLevel: .strong
            ) == .off
        )
        #expect(
            SpokenWordAudioEffectsPolicy.effectiveSmartSpeedLevel(
                space: .music, override: override, globalLevel: .strong
            ) == .off
        )

        #expect(
            SpokenWordAudioEffectsPolicy.effectiveVoiceBoost(
                space: .radio, override: override, globalSpokenWordEnabled: false, globalRadioEnabled: false
            ) == true
        )
        #expect(
            SpokenWordAudioEffectsPolicy.effectiveVoiceBoost(
                space: .radio, override: nil, globalSpokenWordEnabled: true, globalRadioEnabled: true
            ) == true
        )
        #expect(
            SpokenWordAudioEffectsPolicy.effectiveVoiceBoost(
                space: .music, override: override, globalSpokenWordEnabled: true, globalRadioEnabled: true
            ) == false
        )
        #expect(
            SpokenWordAudioEffectsPolicy.effectiveVoiceBoost(
                space: .ambient, override: override, globalSpokenWordEnabled: true, globalRadioEnabled: true
            ) == false
        )
    }

    @Test func storedOverridesCollapseToNilWhenMatchingGlobal() {
        #expect(SpokenWordAudioEffectsPolicy.storedSmartSpeedOverride(for: .standard, global: .standard) == nil)
        #expect(SpokenWordAudioEffectsPolicy.storedSmartSpeedOverride(for: .strong, global: .standard) == .strong)
        #expect(SpokenWordAudioEffectsPolicy.storedVoiceBoostOverride(for: true, global: true) == nil)
        #expect(SpokenWordAudioEffectsPolicy.storedVoiceBoostOverride(for: false, global: true) == false)
    }

    @MainActor
    @Test func preferencesPersistReloadClearAndCarryBookRenames() throws {
        let suite = "SpokenWordAudioEffectsPreferencesTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefs = SpokenWordAudioEffectsPreferences(defaults: defaults)
        prefs.setSmartSpeedLevel(.strong, forScopeID: "book-a")
        prefs.setVoiceBoostEnabled(true, forScopeID: "book-a")
        #expect(prefs.override(forScopeID: "book-a") == SpokenWordAudioEffectsOverride(smartSpeedLevel: .strong, voiceBoostEnabled: true))

        let reloaded = SpokenWordAudioEffectsPreferences(defaults: defaults)
        #expect(reloaded.override(forScopeID: "book-a") == SpokenWordAudioEffectsOverride(smartSpeedLevel: .strong, voiceBoostEnabled: true))

        reloaded.carryBookState(renames: ["book-a": "book-b"])
        #expect(reloaded.override(forScopeID: "book-b") == SpokenWordAudioEffectsOverride(smartSpeedLevel: .strong, voiceBoostEnabled: true))

        reloaded.clear(forScopeID: "book-a")
        #expect(reloaded.override(forScopeID: "book-a") == nil)
    }
}
