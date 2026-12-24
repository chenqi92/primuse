#if os(iOS)
import AVFoundation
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

extension WatchSessionBridge {
    /// 手表上写的歌名、歌手和专辑。有声书、播客和 iPhone 的锁屏写同一份名字:书名和正在听的章节、这一集和节目名。
    static func text(
        for song: Song?, player: AudioPlayerService?, library: MusicLibrary?
    ) -> (title: String, artist: String, album: String) {
        guard let song else { return ("", "", "") }
        if let player, player.currentSong?.id == song.id, let names = player.spokenWordNames {
            return (names.title, names.secondLine ?? "", names.albumLine)
        }
        return (song.title, library?.artistDisplayName(for: song) ?? "", song.albumTitle ?? "")
    }

    static func readOutputRoute() -> WatchOutputRoute {
        guard let port = AVAudioSession.sharedInstance().currentRoute.outputs.first else {
            return WatchOutputRoute(name: "", kind: "")
        }
        let kind: String
        switch port.portType {
        case .builtInSpeaker, .builtInReceiver: kind = "iphone"
        case .headphones, .usbAudio, .lineOut: kind = "headphones"
        case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: kind = "bluetooth"
        case .airPlay: kind = "airplay"
        case .carAudio: kind = "car"
        case .HDMI: kind = "display"
        default: kind = "other"
        }
        return WatchOutputRoute(name: port.portName, kind: kind)
    }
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
        ]
    }
}

extension WatchSessionBridge {
    func populateSpokenWordEffectsExtras(
        _ extras: inout WatchStateExtras,
        player: AudioPlayerService,
        defaults: UserDefaults = .standard
    ) {
        if player.isLiveRadio {
            let showVoiceBoost = NowPlayingRadioControlLayout.isVoiceBoostControlShown(in: defaults)
                && player.canToggleCurrentRadioVoiceEnhancement
            extras.canToggleVoiceBoost = showVoiceBoost
            extras.voiceBoostEnabled = showVoiceBoost && player.currentEffectiveVoiceBoostEnabled
            return
        }
        guard player.currentItemIsSpokenWord else { return }
        extras.canCyclePlaybackRate = true
        let supportsLocalDSP = !player.isSystemMediaPlaybackActive
        extras.canToggleVoiceBoost = supportsLocalDSP
        extras.voiceBoostEnabled = supportsLocalDSP && player.currentEffectiveVoiceBoostEnabled
        extras.canCycleSmartSpeed = supportsLocalDSP
        extras.smartSpeedLevel = supportsLocalDSP
            ? player.currentEffectiveSmartSpeedLevel.rawValue
            : SmartSpeedLevel.off.rawValue
    }

    func handleSpokenWordEffectsCommand(
        _ command: String,
        player: AudioPlayerService,
        defaults: UserDefaults = .standard
    ) -> Bool {
        switch command {
        case "toggleVoiceBoost":
            if player.isLiveRadio {
                guard NowPlayingRadioControlLayout.isVoiceBoostControlShown(in: defaults),
                      player.canToggleCurrentRadioVoiceEnhancement else { return true }
                player.toggleVoiceBoostForCurrentItem()
                return true
            }
            guard player.currentItemIsSpokenWord, !player.isSystemMediaPlaybackActive else { return true }
            player.toggleVoiceBoostForCurrentItem()
            return true
        case "cycleSmartSpeed":
            guard player.currentItemIsSpokenWord, !player.isLiveRadio, !player.isSystemMediaPlaybackActive else { return true }
            _ = player.cycleSmartSpeedLevelForCurrentItem()
            return true
        case "cyclePlaybackRate":
            guard player.currentItemIsSpokenWord, !player.isLiveRadio else { return true }
            player.setSpokenWordRateForCurrentBook(
                SpokenWordPlaybackRatePolicy.cycledPreset(after: player.currentSpokenWordRate)
            )
            return true
        default:
            return false
        }
    }
}
#endif
