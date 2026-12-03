#if os(iOS)
@preconcurrency import CarPlay
import OSLog
import PrimuseKit

private let carplayLog = Logger(subsystem: "com.welape.yuanyin", category: "CarPlay")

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

    struct AudioQualityPopupContext: Equatable {
        let songID: String
    }

    /// 弹窗盖着时点不到正在播放页的键：能点到却还有 `presentedTemplate`，是上一个弹窗被系统收掉后留下的，先收掉再弹。
    func showAudioQuality() {
        let player = AppServices.shared.playerService
        guard let song = player.currentSong, !player.isLiveRadio, let controller = interfaceController else { return }
        guard let stale = controller.presentedTemplate else { return presentAudioQuality(song, on: controller) }
        carplayLog.notice("📱 audio quality popup: dismissing leftover \(String(describing: type(of: stale)), privacy: .public)")
        controller.dismissTemplate(animated: false) { [weak self] _, _ in
            Task { @MainActor in self?.presentAudioQuality(song, on: controller) }
        }
    }

    private func presentAudioQuality(_ song: Song, on controller: CPInterfaceController) {
        guard interfaceController === controller, AppServices.shared.playerService.currentSong?.id == song.id else { return }
        controller.presentTemplate(audioQualityPopupTemplate(for: song), animated: true) { success, error in
            guard !success || error != nil else { return }
            carplayLog.error("📱 audio quality popup not presented: \(error?.localizedDescription ?? "rejected", privacy: .public)")
        }
    }

    func audioQualityPopupTemplate(
        for song: Song,
        sourcesStore: SourcesStore = AppServices.shared.sourcesStore,
        sourceManager: SourceManager = AppServices.shared.sourceManager,
        player: AudioPlayerService = AppServices.shared.playerService,
        maximumActionCount: Int = Int(CPAlertTemplate.maximumActionCount)
    ) -> CPAlertTemplate {
        let presentation = audioQualityPopupPresentation(
            for: song, sourcesStore: sourcesStore, sourceManager: sourceManager, player: player,
            maximumActionCount: maximumActionCount
        )
        let context = AudioQualityPopupContext(songID: song.id)
        let actions = presentation.actions.map { spec in
            CPAlertAction(title: spec.title, style: spec.isCancelStyle ? .cancel : .default) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let controller = self.interfaceController else { return }
                    if let presented = controller.presentedTemplate {
                        guard let alert = presented as? CPAlertTemplate,
                              alert.userInfo as? AudioQualityPopupContext == context else { return }
                        do { try await controller.dismissTemplate(animated: true) } catch { return }
                    }
                    guard case .selectQuality(let preference) = spec.kind,
                          self.interfaceController === controller,
                          player.currentSong?.id == song.id,
                          !player.isLiveRadio else { return }
                    await player.applyStreamQualityPreference(preference)
                    self.refreshNowPlayingButtons()
                }
            }
        }
        let template = CPAlertTemplate(titleVariants: presentation.titleVariants, actions: actions)
        template.userInfo = context
        return template
    }
}
#endif
