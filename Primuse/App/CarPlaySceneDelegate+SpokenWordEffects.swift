#if os(iOS)
@preconcurrency import CarPlay
import PrimuseKit
import UIKit

extension CarPlaySceneDelegate {
    func nowPlayingSpokenWordEffectsSections() -> [CPListSection] {
        let player = AppServices.shared.playerService
        guard player.currentItemIsSpokenWord, !player.isLiveRadio, !player.isSystemMediaPlaybackActive else { return [] }
        var items: [CPListItem] = []

        let voiceBoostOn = player.currentEffectiveVoiceBoostEnabled
        let voiceItem = CPListItem(
            text: String(localized: "spoken_word_voice_boost"),
            detailText: String(localized: voiceBoostOn ? "a11y_value_on" : "a11y_value_off"),
            image: Self.symbolImage(voiceBoostOn ? "waveform.circle.fill" : "waveform")
        )
        voiceItem.handler = { [weak self] _, completion in
            Task { @MainActor in
                AppServices.shared.playerService.toggleVoiceBoostForCurrentItem()
                self?.refreshNowPlayingButtons()
                completion()
            }
        }
        items.append(voiceItem)

        let smartLevel = player.currentEffectiveSmartSpeedLevel
        let smartItem = CPListItem(
            text: String(localized: "spoken_word_smart_speed"),
            detailText: NSLocalizedString(smartLevel.titleKey, comment: ""),
            image: Self.symbolImage(smartLevel.isEnabled ? "gauge.with.dots.needle.67percent" : "gauge.with.dots.needle.0percent")
        )
        smartItem.handler = { [weak self] _, completion in
            Task { @MainActor in
                _ = AppServices.shared.playerService.cycleSmartSpeedLevelForCurrentItem()
                self?.refreshNowPlayingButtons()
                completion()
            }
        }
        items.append(smartItem)

        return [CPListSection(items: items)]
    }
}
#endif
