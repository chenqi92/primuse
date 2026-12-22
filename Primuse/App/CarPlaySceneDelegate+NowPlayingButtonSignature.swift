#if os(iOS)
import enum MusicKit.AudioVariant
import PrimuseKit
import UIKit

extension CarPlaySceneDelegate {
    /// 车机单独冷启动时，播放页可能比手机恢复队列更早出现。
    func restoreCarPlayNowPlayingIfNeeded(generation: Int) {
        guard AppServices.shared.playerService.currentSong == nil else { return }
        Task { @MainActor [weak self] in
            guard await AppServices.shared.awaitPlaybackSessionRestore(timeout: nil),
                  let self, self.isConnected(generation: generation) else { return }
            self.synchronizeCarPlayNowPlaying()
        }
    }

    func synchronizeCarPlayNowPlaying() {
        guard interfaceController != nil else { return }
        let player = AppServices.shared.playerService
        guard player.currentSong != nil else { return }
        player.refreshCarPlayNowPlayingInfo()
        refreshNowPlayingButtonsIfNeeded()
    }

    struct NowPlayingButtonSignature: Equatable {
        let topAction: CarPlayTopRightAction
        let topRightAudioInfoStyle: CarPlayTopRightAudioInfoStyle
        let minimal: Bool
        let actions: [CarPlayNowPlayingAction]
        let enabledActions: [Bool]
        let selectedActions: [Bool]
        let songID: String?
        let isLiveRadio: Bool
        let isSpokenWord: Bool
        let shuffle: Bool
        let repeatMode: RepeatMode
        let liked: Bool
        let likeStyle: LikeSymbolStyle
        let rate: Float
        let voiceBoostEnabled: Bool
        let canToggleRadioVoiceBoost: Bool
        let smartSpeedLevel: SmartSpeedLevel
        let skipBackward: Int
        let skipForward: Int
        let quality: CarPlayAudioQualityText?
        let hasAlbum: Bool
        let hasArtist: Bool
        let hasLinkedArtists: Bool
        let scale: CGFloat
    }
}

extension AudioPlayerService {
    var carPlayAudioQuality: CarPlayAudioQualityText? {
        currentSong.map { carPlayAudioQuality(for: $0) }
    }

    func carPlayAudioQuality(
        for song: Song, playback: AppleMusicService.PlaybackAudio? = AppServices.shared.appleMusic.playbackAudio
    ) -> CarPlayAudioQualityText {
        let isCurrent = song.id == currentSong?.id
        let plan = isCurrent ? activeTranscodePlan : .original
        guard isCurrent, isAppleMusicMode, !isCastingMode, let playback,
              playback.requestID == activeAppleMusicRequestID, playback.matches(song, player: self) else {
            return CarPlayAudioQualityText(song: song, transcodePlan: plan)
        }
        return CarPlayAudioQualityText(song: song, transcodePlan: plan, appleMusicBadge: playback.carPlayBadge)
    }
}

private extension AppleMusicService.PlaybackAudio {
    @MainActor
    func matches(_ song: Song, player: AudioPlayerService) -> Bool {
        // 同一首歌可以在队列中出现多次；托管队列的条目也可能使用不同的资料库和目录 ID。
        if let queueEntryID, player.isPrimuseManagingAppleMusicQueue {
            guard player.queueEntries.indices.contains(player.currentIndex) else { return false }
            let entry = player.queueEntries[player.currentIndex]
            return entry.id == queueEntryID && entry.song.id == song.id
        }
        return itemID == song.filePath
    }

    var carPlayBadge: (symbol: String?, title: String)? {
        func waveform(_ quality: AudioQuality, title: String? = nil) -> (String, String) {
            (NowPlayingAudioTagBadgePolicy.symbolName(for: quality, isTranscoded: false), title ?? quality.displayName)
        }
        switch variant {
        case .highResolutionLossless: return (nil, AudioQuality.hiRes.displayName)
        case .lossless: return waveform(.lossless)
        case .lossyStereo: return waveform(.standard, title: PMString(PrimuseKit.AudioVariant.lossyStereo.localizationKey))
        case .dolbyAtmos, .dolbyAudio:
            let format: PrimuseKit.AudioVariant = variant == .dolbyAtmos ? .dolbyAtmos : .dolbyAudio
            return (NowPlayingAudioTagBadgePolicy.spatialAudioSymbolName, PMString(format.localizationKey))
        case .spatialAudio:
            return (NowPlayingAudioTagBadgePolicy.spatialAudioSymbolName, String(localized: "spatial_audio"))
        @unknown default: return nil
        }
    }
}
#endif
