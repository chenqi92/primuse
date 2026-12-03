import Foundation
import WatchKit

/// Sendable 状态快照 ── 把 WCSession 传过来的 `[String: Any]` 在 nonisolated
/// 上下文里立刻解包成具体类型, 再跨 actor 投递。Swift 6 严格并发下 [String:
/// Any] 不是 Sendable, 直接捕获会编译报错。
struct ContextSnapshot: Sendable {
    let songID: String
    let title: String
    let artist: String
    let album: String
    let isPlaying: Bool
    let isLoading: Bool
    let isLiveStream: Bool
    let duration: TimeInterval
    let currentTime: TimeInterval
    let currentTimeAnchor: TimeInterval
    let queueCount: Int
    let currentLyric: String
    let accentR: Double
    let accentG: Double
    let accentB: Double
    let canLike: Bool
    let isLiked: Bool
    let offersPlaybackModes: Bool
    let playbackMode: String
    let allowsShuffle: Bool
    let skipBackwardSeconds: Int
    let skipForwardSeconds: Int
    let skipBackwardSymbol: String
    let skipForwardSymbol: String
    let canSwitchStation: Bool
    let hasLyrics: Bool
    let nextLyric: String
    let outputName: String
    let outputKind: String
    let playbackRate: Double
    let volumeChangedAt: TimeInterval
    let canToggleRadioVoiceEnhance: Bool
    let radioVoiceEnhanceEnabled: Bool

    init(_ ctx: [String: Any]) {
        songID = ctx["songID"] as? String ?? ""
        title = ctx["title"] as? String ?? ""
        artist = ctx["artist"] as? String ?? ""
        album = ctx["album"] as? String ?? ""
        isPlaying = ctx["isPlaying"] as? Bool ?? false
        isLoading = ctx["isLoading"] as? Bool ?? false
        isLiveStream = ctx["isLiveStream"] as? Bool ?? false
        duration = (ctx["duration"] as? Double).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? 0
        currentTime = (ctx["currentTime"] as? Double).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? 0
        currentTimeAnchor = ctx["currentTimeAnchor"] as? Double ?? Date().timeIntervalSince1970
        queueCount = ctx["queueCount"] as? Int ?? 0
        currentLyric = ctx["currentLyric"] as? String ?? ""
        accentR = ctx["accentR"] as? Double ?? 0.078
        accentG = ctx["accentG"] as? Double ?? 0.490
        accentB = ctx["accentB"] as? Double ?? 0.541
        // 以下是后加的键, 旧版 iPhone 不带时按「没有这项」处理。
        canLike = ctx["canLike"] as? Bool ?? false
        isLiked = ctx["isLiked"] as? Bool ?? false
        offersPlaybackModes = ctx["offersPlaybackModes"] as? Bool ?? false
        playbackMode = ctx["playbackMode"] as? String ?? ""
        allowsShuffle = ctx["allowsShuffle"] as? Bool ?? false
        skipBackwardSeconds = ctx["skipBackwardSeconds"] as? Int ?? 0
        skipForwardSeconds = ctx["skipForwardSeconds"] as? Int ?? 0
        skipBackwardSymbol = ctx["skipBackwardSymbol"] as? String ?? ""
        skipForwardSymbol = ctx["skipForwardSymbol"] as? String ?? ""
        canSwitchStation = ctx["canSwitchStation"] as? Bool ?? false
        // 旧版 iPhone 不报这项: 有当前行就当作有歌词。
        hasLyrics = ctx["hasLyrics"] as? Bool ?? !currentLyric.isEmpty
        nextLyric = ctx["nextLyric"] as? String ?? ""
        outputName = ctx["outputName"] as? String ?? ""
        outputKind = ctx["outputKind"] as? String ?? ""
        let rate = ctx["playbackRate"] as? Double ?? 1
        playbackRate = rate.isFinite && rate > 0 ? rate : 1
        volumeChangedAt = ctx["volumeChangedAt"] as? Double ?? 0
        canToggleRadioVoiceEnhance = ctx["canToggleRadioVoiceEnhance"] as? Bool ?? false
        radioVoiceEnhanceEnabled = ctx["radioVoiceEnhanceEnabled"] as? Bool ?? false
    }
}

extension WatchPlayerStore {
    func toggleRadioVoiceEnhance() {
        guard canToggleRadioVoiceEnhance, !isOfflinePlayback else { return }
        guard canSendRealtimeCommand else {
            requestCurrentState()
            return
        }
        WKInterfaceDevice.current().play(.click)
        let previous = radioVoiceEnhanceEnabled
        radioVoiceEnhanceEnabled.toggle()
        send(["command": "toggleRadioVoiceEnhance"]) { [weak self] in
            self?.radioVoiceEnhanceEnabled = previous
        }
    }
}
