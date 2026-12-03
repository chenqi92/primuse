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

    @Test func perItemOverridesFollowGlobalByDefaultAndApplyOnlyToSpokenSpaces() {
        let override = SpokenWordAudioEffectsOverride(smartSpeedLevel: .strong, voiceBoostEnabled: true)

        #expect(
            SpokenWordAudioEffectsPolicy.effectiveSmartSpeedLevel(
                space: .podcast, override: nil, globalLevel: .off
            ) == .off
        )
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
                space: .spokenWord, override: nil, globalSpokenWordEnabled: false
            ) == false
        )
        #expect(
            SpokenWordAudioEffectsPolicy.effectiveVoiceBoost(
                space: .podcast, override: override, globalSpokenWordEnabled: false
            ) == true
        )
        #expect(
            SpokenWordAudioEffectsPolicy.effectiveVoiceBoost(
                space: .radio, override: nil, globalSpokenWordEnabled: true
            ) == false
        )
        #expect(
            SpokenWordAudioEffectsPolicy.effectiveVoiceBoost(
                space: .radio, override: override, globalSpokenWordEnabled: false
            ) == true
        )
        #expect(
            SpokenWordAudioEffectsPolicy.effectiveVoiceBoost(
                space: .radio, override: nil, globalSpokenWordEnabled: false, globalRadioEnabled: true
            ) == true
        )
        #expect(
            SpokenWordAudioEffectsPolicy.effectiveVoiceBoost(
                space: .music, override: override, globalSpokenWordEnabled: true
            ) == false
        )
        #expect(
            SpokenWordAudioEffectsPolicy.effectiveVoiceBoost(
                space: .ambient, override: override, globalSpokenWordEnabled: true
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

    @Test func podcastShowBookIDMatchesEpisodePlaybackSongScope() throws {
        let feedURL = try #require(URL(string: "https://example.com/feed.xml"))
        let audioURL = try #require(URL(string: "https://example.com/ep1.mp3"))
        let show = PodcastShow(
            id: "show-1",
            feedURL: feedURL,
            title: "Daily Tech",
            author: "Host",
            subscribedAt: Date()
        )
        let episode = PodcastEpisode(
            id: "ep-1",
            showID: show.id,
            guid: "guid-1",
            title: "Episode 1",
            enclosureURL: audioURL,
            firstSeenAt: Date()
        )
        let episodeSong = PodcastPlaybackSong.song(for: episode, show: show)
        let episodeBookID = SpokenWordBookGrouping.bookID(for: SpokenWordBookItem(song: episodeSong))
        #expect(PodcastPlaybackSong.bookID(for: show) == episodeBookID)
    }
}
