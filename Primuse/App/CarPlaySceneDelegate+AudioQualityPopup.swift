#if os(iOS)
@preconcurrency import CarPlay
import PrimuseKit

extension CarPlaySceneDelegate {
    /// 音质弹窗里显示什么、给哪几个选项(`audioQualityPopupTemplate` 拿它建 `CPAlertTemplate`)。
    /// 单独拿出来:测试核对的是这份决定本身 —— 车机框架会按自己允许的个数截掉 `CPAlertTemplate` 的按钮
    /// (带 CarPlay 权限的构建里是这样),从建好的模板上读不出决定了什么。
    func audioQualityPopupPresentation(
        for song: Song,
        sourcesStore: SourcesStore,
        sourceManager: SourceManager,
        player: AudioPlayerService,
        maximumActionCount: Int
    ) -> CarPlayAudioQualityPopupPolicy.Presentation {
        let quality = CarPlayAudioQualityText(song: song, transcodePlan: player.activeTranscodePlan)
        let outputRate: String?
        if !player.isSystemAudioPlaybackActive, !player.isCastingMode {
            outputRate = NowPlayingAudioInfoTextPolicy.output(
                sourceSampleRate: nil,
                outputSampleRate: player.audioEngine.observedOutputSampleRate
            )?.rateText
        } else {
            outputRate = nil
        }
        let supportsSwitching: Bool
        if !player.isLiveRadio,
           !player.isSystemAudioPlaybackActive,
           !player.isCastingMode,
           let source = sourcesStore.source(id: song.sourceID) {
            supportsSwitching = sourceManager.supportsUserAdaptiveStreamQuality(for: song, source: source)
        } else {
            supportsSwitching = false
        }
        let labels = CarPlayAudioQualityPopupPolicy.Labels(
            original: StreamQualityPreference.original.displayName,
            kbps320: StreamQualityPreference.kbps320.displayName,
            kbps256: StreamQualityPreference.kbps256.displayName,
            kbps192: StreamQualityPreference.kbps192.displayName,
            kbps128: StreamQualityPreference.kbps128.displayName,
            ok: String(localized: "carplay_ok"),
            originalFilePrefix: String(localized: "carplay_audio_original"),
            outputPrefix: String(localized: "audio_output"),
            fallbackTitle: String(localized: "carplay_top_audioInfo")
        )
        return CarPlayAudioQualityPopupPolicy.presentation(
            quality: quality,
            outputSampleRateText: outputRate,
            supportsBitrateSwitching: supportsSwitching,
            activePreference: player.activeStreamQualityPreference,
            maximumActionCount: maximumActionCount,
            labels: labels
        )
    }
}
#endif
