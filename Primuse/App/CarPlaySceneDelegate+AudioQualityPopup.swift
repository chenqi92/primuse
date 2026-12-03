#if os(iOS)
@preconcurrency import CarPlay
import OSLog
import PrimuseKit
import UIKit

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
        maximumActionCount: Int,
        navigation: CarPlayAudioQualityPopupPolicy.Navigation = .none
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
            fallbackTitle: String(localized: "carplay_top_audioInfo"),
            goToAlbum: String(localized: "go_to_album"),
            goToArtist: String(localized: "go_to_artist")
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

    struct AudioQualityPopupContext: Equatable {
        let songID: String
    }

    /// 先读这首能去哪儿 —— 和点「前往专辑 / 艺人」时读的是同一处(`CarPlayNowPlayingNavigationCache.targets`),
    /// 有专辑才给「前往专辑」,有艺人才给「前往艺人」,读完歌换了就不弹。
    /// 弹窗盖着时点不到正在播放页的键：能点到却还有 `presentedTemplate`，是上一个弹窗被系统收掉后留下的，先收掉再弹。
    func showAudioQuality() {
        let player = AppServices.shared.playerService
        guard let song = player.currentSong, !player.isLiveRadio, let controller = interfaceController else { return }
        Task { @MainActor [weak self] in
            let targets = await CarPlayNowPlayingNavigationCache.targets(for: song, in: AppServices.shared.musicLibrary)
            guard let self, self.interfaceController === controller,
                  player.currentSong?.id == song.id, !player.isLiveRadio else { return }
            let navigation = CarPlayAudioQualityPopupPolicy.Navigation(
                hasAlbum: targets.album != nil, hasArtist: !targets.artists.isEmpty
            )
            guard let stale = controller.presentedTemplate else {
                return self.presentAudioQuality(song, navigation: navigation, on: controller)
            }
            carplayLog.notice("📱 audio quality popup: dismissing leftover \(String(describing: type(of: stale)), privacy: .public)")
            controller.dismissTemplate(animated: false) { [weak self] _, _ in
                Task { @MainActor in self?.presentAudioQuality(song, navigation: navigation, on: controller) }
            }
        }
    }

    private func presentAudioQuality(
        _ song: Song, navigation: CarPlayAudioQualityPopupPolicy.Navigation, on controller: CPInterfaceController
    ) {
        let player = AppServices.shared.playerService
        guard interfaceController === controller, player.currentSong?.id == song.id else { return }
        let limit = Int(CPAlertTemplate.maximumActionCount)
        let presentation = audioQualityPopupPresentation(
            for: song, sourcesStore: AppServices.shared.sourcesStore, sourceManager: AppServices.shared.sourceManager,
            player: player, maximumActionCount: limit, navigation: navigation
        )
        carplayLog.notice("📱 audio quality popup: \(presentation.layout == .alert ? "alert" : "list", privacy: .public) rows=\(presentation.actions.count, privacy: .public) max=\(limit, privacy: .public) album=\(navigation.hasAlbum, privacy: .public) artist=\(navigation.hasArtist, privacy: .public)")
        switch presentation.layout {
        case .alert:
            controller.presentTemplate(audioQualityAlert(presentation, song: song, player: player), animated: true) { success, error in
                guard !success || error != nil else { return }
                carplayLog.error("📱 audio quality popup not presented: \(error?.localizedDescription ?? "rejected", privacy: .public)")
            }
        case .list:
            // 正在播放页上只能再推列表;弹窗放不下码率键加去处时走这条。
            safePush(audioQualityList(presentation, song: song, player: player), label: "AudioQuality")
        }
    }

    /// 总是建弹窗那一种(测试核对弹窗本身用);车上真正出来的是哪一种见 `audioQualityTemplate`。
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
        return audioQualityAlert(presentation, song: song, player: player)
    }

    /// 点音频信息时真正出来的那一个:弹窗,或放不下时推的列表。
    func audioQualityTemplate(
        for song: Song,
        sourcesStore: SourcesStore = AppServices.shared.sourcesStore,
        sourceManager: SourceManager = AppServices.shared.sourceManager,
        player: AudioPlayerService = AppServices.shared.playerService,
        maximumActionCount: Int = Int(CPAlertTemplate.maximumActionCount),
        navigation: CarPlayAudioQualityPopupPolicy.Navigation
    ) -> CPTemplate {
        let presentation = audioQualityPopupPresentation(
            for: song, sourcesStore: sourcesStore, sourceManager: sourceManager, player: player,
            maximumActionCount: maximumActionCount, navigation: navigation
        )
        switch presentation.layout {
        case .alert: return audioQualityAlert(presentation, song: song, player: player)
        case .list: return audioQualityList(presentation, song: song, player: player)
        }
    }

    private func audioQualityAlert(
        _ presentation: CarPlayAudioQualityPopupPolicy.Presentation, song: Song, player: AudioPlayerService
    ) -> CPAlertTemplate {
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
                    await self.performAudioQualityChoice(spec.kind, song: song, player: player, controller: controller)
                }
            }
        }
        let template = CPAlertTemplate(titleVariants: presentation.titleVariants, actions: actions)
        template.userInfo = context
        return template
    }

    /// 列表版:最上面一行写规格(第二行是原始文件或实际输出),下面是码率各档,再下面是去处。
    /// 点了哪一行都先退回正在播放页,和弹窗点了先收起一样。
    private func audioQualityList(
        _ presentation: CarPlayAudioQualityPopupPolicy.Presentation, song: Song, player: AudioPlayerService
    ) -> CPListTemplate {
        let context = AudioQualityPopupContext(songID: song.id)
        let lines = (presentation.titleVariants.first ?? "").split(separator: "\n", maxSplits: 1).map(String.init)
        var sections: [CPListSection] = []
        if let first = lines.first {
            sections.append(CPListSection(items: [
                CPListItem(text: first, detailText: lines.dropFirst().first, image: Self.symbolImage("waveform"))
            ]))
        }
        func row(_ spec: CarPlayAudioQualityPopupPolicy.Action) -> CPListItem {
            let symbol: String? = switch spec.kind {
            case .goToAlbum: "square.stack"
            case .goToArtist: "music.mic"
            case .selectQuality, .dismiss: nil
            }
            let item = CPListItem(text: spec.title, detailText: nil, image: symbol.map(Self.symbolImage))
            if symbol != nil { item.accessoryType = .disclosureIndicator }
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    defer { completion() }
                    guard let self, let controller = self.interfaceController else { return }
                    if controller.topTemplate?.userInfo as? AudioQualityPopupContext == context {
                        do { _ = try await controller.popTemplate(animated: spec.kind == .dismiss) } catch { return }
                    }
                    await self.performAudioQualityChoice(spec.kind, song: song, player: player, controller: controller)
                }
            }
            return item
        }
        let isDestination: (CarPlayAudioQualityPopupPolicy.Action) -> Bool = { $0.kind == .goToAlbum || $0.kind == .goToArtist }
        let qualityRows = presentation.actions.filter { !isDestination($0) }.map(row)
        let destinationRows = presentation.actions.filter(isDestination).map(row)
        if !qualityRows.isEmpty { sections.append(CPListSection(items: qualityRows)) }
        if !destinationRows.isEmpty { sections.append(CPListSection(items: destinationRows)) }
        let template = CPListTemplate(title: String(localized: "carplay_top_audioInfo"), sections: sections)
        template.userInfo = context
        return template
    }

    private func performAudioQualityChoice(
        _ kind: CarPlayAudioQualityPopupPolicy.ActionKind, song: Song, player: AudioPlayerService,
        controller: CPInterfaceController
    ) async {
        guard interfaceController === controller, player.currentSong?.id == song.id, !player.isLiveRadio else { return }
        switch kind {
        case .selectQuality(let preference):
            await player.applyStreamQualityPreference(preference)
            refreshNowPlayingButtons()
        case .goToAlbum: await openCurrentSong(artistsOnly: false)
        case .goToArtist: await openCurrentSong(artistsOnly: true)
        case .dismiss: break
        }
    }

    /// 歌换了(或转成电台)时,上一首的音质弹窗收起、列表退回去:里面写的规格和去处都是上一首的。
    func closeStaleAudioQuality() {
        let player = AppServices.shared.playerService
        guard let controller = interfaceController else { return }
        func isStale(_ template: CPTemplate?) -> Bool {
            guard let context = template?.userInfo as? AudioQualityPopupContext else { return false }
            return context.songID != player.currentSong?.id || player.isLiveRadio
        }
        if controller.presentedTemplate is CPAlertTemplate, isStale(controller.presentedTemplate) {
            controller.dismissTemplate(animated: true, completion: nil)
        }
        if controller.topTemplate is CPListTemplate, isStale(controller.topTemplate) {
            controller.popTemplate(animated: true, completion: nil)
        }
    }
}
#endif
