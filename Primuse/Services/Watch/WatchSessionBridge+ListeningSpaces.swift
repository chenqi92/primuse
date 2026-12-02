#if os(iOS)
import Foundation
import PrimuseKit

/// Sendable 命令载体 ── 把 WCSession 来的 `[String: Any]` 在 nonisolated
/// 上下文里立刻拆出标量字段。Swift 6 严格并发不允许跨 actor 传 Any。
struct WatchCommand: Sendable {
    let command: String
    let time: Double?
    let songID: String?
    let liked: Bool?
    let mode: String?

    init(_ message: [String: Any]) {
        command = message["command"] as? String ?? ""
        time = message["time"] as? Double
        songID = message["songID"] as? String
        liked = message["liked"] as? Bool
        mode = message["mode"] as? String
    }
}

/// iPhone 现在把声音放到哪: kind 给手表挑图标, name 是系统给的设备名。
struct WatchOutputRoute: Equatable {
    let name: String
    let kind: String
}

/// 推给手表的附加状态, 跟着每条状态消息一起走。旧版手表不认这些键, 照常显示。
struct WatchStateExtras: Equatable {
    var canLike = false
    var isLiked = false
    var offersPlaybackModes = false
    var playbackMode = PlaybackOrderMode.sequential.rawValue
    var allowsShuffle = false
    var skipBackwardSeconds = 0
    var skipForwardSeconds = 0
    var skipBackwardSymbol = ""
    var skipForwardSymbol = ""
    var canSwitchStation = false
    var hasLyrics = false
    var nextLyric = ""
    var outputName = ""
    var outputKind = ""
    var playbackRate = 1.0
    var volumeChangedAt: TimeInterval = 0
    var canToggleVoiceBoost = false
    var voiceBoostEnabled = false
    var canCycleSmartSpeed = false
    var smartSpeedLevel = SmartSpeedLevel.off.rawValue
    var canCyclePlaybackRate = false
    var canAddBookmark = false

    var withoutTransientFields: Self {
        var copy = self
        copy.nextLyric = ""
        copy.volumeChangedAt = 0
        return copy
    }

    var payload: [String: Any] {
        [
            "canLike": canLike,
            "isLiked": isLiked,
            "offersPlaybackModes": offersPlaybackModes,
            "playbackMode": playbackMode,
            "allowsShuffle": allowsShuffle,
            "skipBackwardSeconds": skipBackwardSeconds,
            "skipForwardSeconds": skipForwardSeconds,
            "skipBackwardSymbol": skipBackwardSymbol,
            "skipForwardSymbol": skipForwardSymbol,
            "canSwitchStation": canSwitchStation,
            "hasLyrics": hasLyrics,
            "nextLyric": nextLyric,
            "outputName": outputName,
            "outputKind": outputKind,
            "playbackRate": playbackRate,
            "volumeChangedAt": volumeChangedAt,
            "canToggleVoiceBoost": canToggleVoiceBoost,
            "voiceBoostEnabled": voiceBoostEnabled,
            "canCycleSmartSpeed": canCycleSmartSpeed,
            "smartSpeedLevel": smartSpeedLevel,
            "canCyclePlaybackRate": canCyclePlaybackRate,
            "canAddBookmark": canAddBookmark,
        ]
    }
}

extension WatchSessionBridge {
    /// 填充手表的跨空间有声与电台控制状态（人声增强、智能速度档位、语速循环、一键书签）。
    func populateListeningSpaceExtras(_ extras: inout WatchStateExtras, player: AudioPlayerService) {
        if player.isLiveRadio {
            extras.canToggleVoiceBoost = player.canToggleCurrentRadioVoiceBoost
            extras.voiceBoostEnabled = player.currentEffectiveVoiceBoostEnabled
            return
        }
        guard player.currentItemIsSpokenWord else { return }
        extras.canToggleVoiceBoost = true
        extras.voiceBoostEnabled = player.currentEffectiveVoiceBoostEnabled
        extras.canCycleSmartSpeed = !player.isSystemAudioPlaybackActive
        extras.smartSpeedLevel = player.currentEffectiveSmartSpeedLevel.rawValue
        extras.canCyclePlaybackRate = true
        extras.canAddBookmark = true
    }

    /// 处理手表发来的跨空间有声/电台控制命令；命中返回 true。
    func handleListeningSpaceCommand(_ command: String, player: AudioPlayerService) -> Bool {
        switch command {
        case "toggleVoiceBoost":
            if player.isLiveRadio {
                guard player.canToggleCurrentRadioVoiceBoost else { return true }
            } else {
                guard player.currentItemIsSpokenWord else { return true }
            }
            player.toggleVoiceBoostForCurrentItem()
            return true
        case "cycleSmartSpeed":
            guard player.currentItemIsSpokenWord, !player.isLiveRadio else { return true }
            _ = player.cycleSmartSpeedLevelForCurrentItem()
            return true
        case "cyclePlaybackRate":
            guard player.currentItemIsSpokenWord, !player.isLiveRadio else { return true }
            player.setSpokenWordRateForCurrentBook(
                SpokenWordPlaybackRatePolicy.cycledPreset(after: player.currentSpokenWordRate)
            )
            return true
        case "addBookmark":
            guard player.currentItemIsSpokenWord, !player.isLiveRadio else { return true }
            _ = player.addSpokenWordBookmark()
            return true
        default:
            return false
        }
    }
}
#endif
