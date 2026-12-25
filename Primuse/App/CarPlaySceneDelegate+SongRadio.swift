#if os(iOS)
@preconcurrency import CarPlay
import Foundation
import PrimuseKit

extension CarPlaySceneDelegate {
    /// 正在生成的那一台电台，和说明在等什么的那个弹窗。
    struct PendingSongRadio {
        let songID: String
        let task: Task<Void, Never>
        var waitAlert: CPAlertTemplate?
    }

    /// 从正在放的这首开始电台，歌照放。只剩服务器可等时弹一句说明在等什么，可以取消。
    func startSongRadio(from song: Song) {
        // 同一首已经在生成：接着等那一台，不再问一遍。
        guard pendingSongRadio?.songID != song.id else { return }
        cancelSongRadio()
        let services = AppServices.shared
        let player = services.playerService
        let start = SongRadioStartPoint(seed: song, on: player)
        let task = Task { @MainActor [weak self] in
            let answer = await SongRadioBuilder.answer(
                from: song, in: services.musicLibrary, fallbackHold: .carPlay,
                whileOnlyServerIsLeft: { [weak self] in self?.presentSongRadioWait() }
            )
            guard !Task.isCancelled, let self else { return }
            await self.closeSongRadioWait()
            guard !Task.isCancelled else { return }
            self.pendingSongRadio = nil
            guard self.interfaceController != nil, !player.isLiveRadio, !player.currentItemIsSpokenWord else { return }
            switch answer {
            case .ready(let radio): await radio.play(on: player, from: start)
            case .nothingSimilar: self.presentMessage(String(localized: "similar_songs_empty"))
            case .serverDidNotAnswer: self.presentMessage(String(localized: "song_radio_server_no_answer"))
            case .cancelled: break
            }
        }
        pendingSongRadio = PendingSongRadio(songID: song.id, task: task)
    }

    private func presentSongRadioWait() {
        guard pendingSongRadio != nil, let controller = interfaceController,
              controller.presentedTemplate == nil else { return }
        let alert = CPAlertTemplate(
            titleVariants: [String(localized: "song_radio_waiting_server"), String(localized: "song_radio_building")],
            actions: [
                CPAlertAction(title: String(localized: "cancel"), style: .cancel) { [weak self] _ in
                    Task { @MainActor in self?.cancelSongRadio() }
                }
            ]
        )
        pendingSongRadio?.waitAlert = alert
        controller.presentTemplate(alert, animated: true, completion: nil)
    }

    /// 等到了：只收起自己弹的那一个，不动这会儿新弹出来的别的窗。
    private func closeSongRadioWait() async {
        guard let alert = pendingSongRadio?.waitAlert else { return }
        pendingSongRadio?.waitAlert = nil
        guard let controller = interfaceController, controller.presentedTemplate === alert else { return }
        _ = try? await controller.dismissTemplate(animated: true)
    }

    private func cancelSongRadio() {
        guard let pending = pendingSongRadio else { return }
        pendingSongRadio = nil
        pending.task.cancel()
        guard let alert = pending.waitAlert, let controller = interfaceController,
              controller.presentedTemplate === alert else { return }
        controller.dismissTemplate(animated: true, completion: nil)
    }
}
#endif
