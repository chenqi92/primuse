import AppIntents
import Foundation
import PrimuseKit

struct PrimuseToggleVoiceBoostIntent: AppIntent {
    static let title: LocalizedStringResource = "intent_toggle_voice_boost_title"
    static let description = IntentDescription("intent_toggle_voice_boost_description")

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let player = AppServices.shared.playerService
        guard player.currentSong != nil else {
            return .result(dialog: IntentDialog("intent_listening_nothing_playing"))
        }
        guard player.currentItemIsSpokenWord, !player.isLiveRadio, !player.isSystemMediaPlaybackActive else {
            return .result(dialog: IntentDialog("intent_voice_boost_unavailable"))
        }
        player.toggleVoiceBoostForCurrentItem()
        let key = player.currentEffectiveVoiceBoostEnabled
            ? "intent_voice_boost_enabled"
            : "intent_voice_boost_disabled"
        return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: String(localized: String.LocalizationValue(key)))))
    }
}

struct PrimuseCycleSmartSpeedIntent: AppIntent {
    static let title: LocalizedStringResource = "intent_cycle_smart_speed_title"
    static let description = IntentDescription("intent_cycle_smart_speed_description")

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let player = AppServices.shared.playerService
        guard player.currentItemIsSpokenWord, !player.isLiveRadio, !player.isSystemMediaPlaybackActive else {
            return .result(dialog: IntentDialog("intent_smart_speed_unavailable"))
        }
        let next = player.cycleSmartSpeedLevelForCurrentItem()
        let levelTitle = NSLocalizedString(next.titleKey, comment: "")
        let message = String(format: String(localized: "intent_smart_speed_set_format"), levelTitle)
        return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: message)))
    }
}
