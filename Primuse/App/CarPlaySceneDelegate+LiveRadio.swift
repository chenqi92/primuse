#if os(iOS)
@preconcurrency import CarPlay
import Foundation
import PrimuseKit
import UIKit

extension CarPlaySceneDelegate {
    static func shouldShowLiveRadioVoiceBoostButton(
        minimal: Bool,
        isLiveRadio: Bool,
        canToggleVoiceEnhancement: Bool,
        defaults: UserDefaults = .standard
    ) -> Bool {
        !minimal
            && isLiveRadio
            && canToggleVoiceEnhancement
            && NowPlayingRadioControlLayout.isVoiceBoostControlShown(in: defaults)
    }

    /// 直播电台正在播放时的 CarPlay 一键人声增强按钮（仅在用户启用电台人声增强控件且当前流支持时显示）。
    func liveRadioNowPlayingButtons(minimal: Bool) -> [CPNowPlayingButton] {
        let player = AppServices.shared.playerService
        guard Self.shouldShowLiveRadioVoiceBoostButton(
            minimal: minimal,
            isLiveRadio: player.isLiveRadio,
            canToggleVoiceEnhancement: player.canToggleCurrentRadioVoiceEnhancement
        ) else { return [] }
        let active = player.currentEffectiveVoiceBoostEnabled
        let button = CPNowPlayingImageButton(image: Self.symbolImage(active ? "waveform.circle.fill" : "waveform")) { [weak self] _ in
            Task { @MainActor in
                AppServices.shared.playerService.toggleVoiceBoostForCurrentItem()
                self?.refreshNowPlayingButtons()
            }
        }
        button.isSelected = active
        button.accessibilityLabel = String(localized: "spoken_word_voice_boost") + ", "
            + String(localized: active ? "a11y_value_on" : "a11y_value_off")
        return [button]
    }

    func observeRadioControlLayoutChanges(generation: Int) {
        if let observer = radioControlLayoutObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        radioControlLayoutObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.radioControlLayoutObserver != nil,
                      AppServices.shared.playerService.isLiveRadio else { return }
                self.refreshNowPlayingButtonsIfNeeded()
            }
        }
        _ = generation
    }

    func radioStationsSection() -> CPListSection {
        let stations = AppServices.shared.radioStationsStore.stations
        let player = AppServices.shared.playerService
        // 服务端目录(Audio Station 的 SHOUTcast)能镜像几千个台,列表只放得下车机允许的条数;
        // 按优先级顺序截,用户自己排在前面的台总在。切台仍按完整顺序走。
        let listed = stations.prefix(CPListTemplate.maximumItemCount)
        let items = listed.enumerated().map { index, station -> CPListItem in
            let isCurrent = player.isLiveRadio && player.currentRadioStation?.id == station.id
            let detail = isCurrent
                ? (player.radioMetadataTitle ?? station.playbackSubtitle)
                : station.playbackSubtitle
            let item = CPListItem(
                text: station.name,
                detailText: detail,
                image: CarPlayTemplateImages.placeholder("radio")
            )
            if isCurrent {
                item.isPlaying = player.isPlaying
                item.playingIndicatorLocation = .leading
            }
            if CarPlayArtworkLoadPolicy.shouldLoad(index: index) {
                loadArtwork(for: station, into: item)
            }
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    self?.play(station: station, within: stations)
                    completion()
                }
            }
            return item
        }
        return CPListSection(items: items)
    }

    func play(station: RadioStation, within stations: [RadioStation]) {
        let player = AppServices.shared.playerService
        SiriMediaInteractionDonor.donate(station: station)
        let requestID = UUID()
        nowPlayingPresentationTask?.cancel()
        nowPlayingPresentationRequestID = requestID
        nowPlayingPresentationTask = Task { @MainActor [weak self] in
            await player.play(station: station, within: stations)
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                guard !Task.isCancelled else { return }
                if player.isPlaying || player.isLoading { break }
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard let self,
                  !Task.isCancelled,
                  self.nowPlayingPresentationRequestID == requestID else { return }
            if player.isPlaying || player.isLoading {
                if self.layout.opensNowPlayingAfterSelection { self.pushNowPlayingIfNeeded() }
            } else {
                self.presentPlayFailureAlert(songTitle: station.name)
            }
            if self.nowPlayingPresentationRequestID == requestID {
                self.nowPlayingPresentationTask = nil
                self.nowPlayingPresentationRequestID = nil
            }
        }
    }

    func loadArtwork(for station: RadioStation, into item: CPListItem) {
        guard let data = station.logoData else { return }
        let id = UUID()
        let task = Task { [weak self, weak item] in
            defer { self?.artworkTasks[id] = nil }
            let image = await CarPlayArtworkScheduler.shared.image {
                await CarPlayArtworkDecoder.shared.thumbnail(forRadioID: station.id, data: data)
            }
            guard !Task.isCancelled, let image, let item else { return }
            item.setImage(CarPlayTemplateImages.square(image, scale: self?.artworkScale ?? 2))
        }
        artworkTasks[id] = task
    }
}
#endif
