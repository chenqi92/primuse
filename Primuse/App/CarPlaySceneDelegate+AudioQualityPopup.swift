#if os(iOS)
@preconcurrency import CarPlay
import OSLog
import PrimuseKit
import UIKit

private let carplayLog = Logger(subsystem: "com.welape.yuanyin", category: "CarPlay")

@MainActor
protocol CarPlayAudioQualityPresenting: AnyObject {
    var presentedTemplate: CPTemplate? { get }
    func presentTemplate(_ template: CPTemplate, animated: Bool) async throws -> Bool
    func dismissTemplate(animated: Bool) async throws -> Bool
}

extension CPInterfaceController: CarPlayAudioQualityPresenting {}

extension CarPlaySceneDelegate {
    func audioQualityPopupPresentation(
        for song: Song,
        sourcesStore: SourcesStore = AppServices.shared.sourcesStore,
        sourceManager: SourceManager = AppServices.shared.sourceManager,
        player: AudioPlayerService = AppServices.shared.playerService,
        maximumActionCount: Int = Int(CPAlertTemplate.maximumActionCount),
        navigation: CarPlayAudioQualityPopupPolicy.Navigation = .none
    ) -> CarPlayAudioQualityPopupPolicy.Presentation {
        let quality = player.carPlayAudioQuality(for: song)
        let usesLocalEngine = !player.isAppleMusicMode && !player.isSystemAudioPlaybackActive && !player.isCastingMode
        let outputRate: String?
        if usesLocalEngine {
            outputRate = NowPlayingAudioInfoTextPolicy.output(
                sourceSampleRate: nil,
                outputSampleRate: player.audioEngine.observedOutputSampleRate
            )?.rateText
        } else {
            outputRate = nil
        }
        let supportsSwitching: Bool
        if usesLocalEngine, !player.isLiveRadio, let source = sourcesStore.source(id: song.sourceID) {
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
            fallbackTitle: String(localized: "carplay_top_audioInfo"),
            goToAlbum: String(localized: "go_to_album"),
            goToArtist: String(localized: "go_to_artist"),
            streamingQuality: String(localized: "streaming_quality_section"),
            albumAndArtist: [String(localized: "sort_album"), String(localized: "sort_artist")].joined(separator: " / "),
            cancel: String(localized: "cancel")
        )
        return CarPlayAudioQualityPopupPolicy.presentation(
            quality: quality,
            outputSampleRateText: outputRate,
            supportsBitrateSwitching: supportsSwitching,
            activePreference: player.activeStreamQualityPreference,
            maximumActionCount: maximumActionCount,
            navigation: navigation,
            labels: labels
        )
    }

    func showAudioQuality() {
        let player = AppServices.shared.playerService
        guard let song = player.currentSong, !player.isLiveRadio, let controller = interfaceController else { return }
        // 系统有时会留下已经收起的弹窗。只清理点击时的那一个，避免误关查专辑期间出现的新弹窗。
        let previous = controller.presentedTemplate
        Task { @MainActor [weak self, controller] in
            let targets = await CarPlayNowPlayingNavigationCache.targets(for: song, in: AppServices.shared.musicLibrary)
            guard let self, self.interfaceController === controller,
                  player.currentSong?.id == song.id, !player.isLiveRadio else { return }
            if let previous, controller.presentedTemplate === previous {
                _ = try? await controller.dismissTemplate(animated: false)
            }
            let presentation = self.audioQualityPopupPresentation(
                for: song, navigation: .init(hasAlbum: targets.album != nil, hasArtist: !targets.artists.isEmpty)
            )
            let popup = AudioQualityPopup(
                songID: song.id, player: player,
                controller: { [weak self, weak controller] in
                    guard let controller, self?.interfaceController === controller else { return nil }
                    return controller
                },
                refreshButtons: { [weak self] in self?.refreshNowPlayingButtons() },
                openDestination: { [weak self] artistsOnly in await self?.openCurrentSong(artistsOnly: artistsOnly) }
            )
            await popup.present(presentation)
        }
    }

    @MainActor
    final class AudioQualityPopupContext {
        let songID: String
        var handled = false

        init(songID: String) {
            self.songID = songID
        }

        func isCurrent(for player: AudioPlayerService) -> Bool {
            player.currentSong?.id == songID && !player.isLiveRadio
        }
    }

    @MainActor
    struct AudioQualityPopup {
        typealias Policy = CarPlayAudioQualityPopupPolicy

        let songID: String
        let player: AudioPlayerService
        let controller: () -> (any CarPlayAudioQualityPresenting)?
        let refreshButtons: () -> Void
        let openDestination: (_ artistsOnly: Bool) async -> Void

        func present(_ presentation: Policy.Presentation, animated: Bool = true) async {
            let context = AudioQualityPopupContext(songID: songID)
            guard context.isCurrent(for: player), let current = controller(), current.presentedTemplate == nil else { return }
            let template = template(for: presentation, context: context)
            do {
                guard try await current.presentTemplate(template, animated: animated) else {
                    carplayLog.error("Audio quality popup rejected")
                    return
                }
                if !context.isCurrent(for: player), controller() === current, current.presentedTemplate === template {
                    _ = try? await current.dismissTemplate(animated: false)
                }
            } catch {
                carplayLog.error("Audio quality popup not presented: \(error.localizedDescription, privacy: .public)")
            }
        }

        private func template(for presentation: Policy.Presentation, context: AudioQualityPopupContext) -> CPTemplate {
            let actions = presentation.actions.map { spec in
                CPAlertAction(title: spec.title, style: spec.isCancelStyle ? .cancel : .default) { _ in
                    Task { @MainActor in await choose(spec.kind, context: context) }
                }
            }
            let template: CPTemplate
            switch presentation.layout {
            case .alert:
                template = CPAlertTemplate(titleVariants: presentation.titleVariants, actions: actions)
            case .actionSheet:
                let lines = (presentation.titleVariants.first ?? "").split(separator: "\n", maxSplits: 1).map(String.init)
                template = CPActionSheetTemplate(title: lines.first, message: lines.dropFirst().first, actions: actions)
            }
            template.userInfo = context
            return template
        }

        private func choose(_ kind: Policy.ActionKind, context: AudioQualityPopupContext) async {
            guard !context.handled, context.isCurrent(for: player), let current = controller() else { return }
            context.handled = true
            let isSubmenu = if case .submenu = kind { true } else { false }
            // CarPlay 只允许一个模态模板。上一层的迟到回调不能收起同一首歌的新一层。
            if let presented = current.presentedTemplate {
                guard presented.userInfo as? AudioQualityPopupContext === context else { return }
                let dismissed = try? await current.dismissTemplate(animated: !isSubmenu)
                guard dismissed == true || current.presentedTemplate == nil else {
                    context.handled = false
                    return
                }
            }
            guard context.isCurrent(for: player), controller() === current else { return }
            switch kind {
            case .submenu(let menu): await present(menu, animated: false)
            case .selectQuality(let preference):
                await player.applyStreamQualityPreference(preference)
                refreshButtons()
            case .goToAlbum: await openDestination(false)
            case .goToArtist: await openDestination(true)
            case .dismiss: break
            }
        }
    }

    func closeStaleAudioQuality() {
        guard let controller = interfaceController,
              let context = controller.presentedTemplate?.userInfo as? AudioQualityPopupContext else { return }
        if !context.isCurrent(for: AppServices.shared.playerService) {
            controller.dismissTemplate(animated: true, completion: nil)
        }
    }
}
#endif
