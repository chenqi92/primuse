#if os(iOS)
@preconcurrency import CarPlay
import PrimuseKit
import UIKit

extension CarPlaySceneDelegate {
    /// 直播电台正在播放时的 CarPlay 一键人声增强按钮（支持非 HLS 电台流，与手机端共享按电台开关）。
    func liveRadioNowPlayingButtons(minimal: Bool) -> [CPNowPlayingButton] {
        let player = AppServices.shared.playerService
        guard !minimal, player.isLiveRadio, player.canToggleCurrentRadioVoiceEnhancement else { return [] }
        let active = player.currentRadioVoiceEnhancementActive
        let button = CPNowPlayingImageButton(image: Self.symbolImage(active ? "waveform.circle.fill" : "waveform")) { [weak self] _ in
            Task { @MainActor in
                AppServices.shared.playerService.toggleCurrentRadioVoiceEnhancement()
                self?.refreshNowPlayingButtons()
            }
        }
        button.isSelected = active
        button.accessibilityLabel = String(localized: "spoken_word_voice_boost") + ", "
            + String(localized: active ? "a11y_value_on" : "a11y_value_off")
        return [button]
    }
}
#endif
