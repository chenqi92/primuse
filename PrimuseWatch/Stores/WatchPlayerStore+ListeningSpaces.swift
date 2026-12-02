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
    let canToggleVoiceBoost: Bool
    let voiceBoostEnabled: Bool
    let canCycleSmartSpeed: Bool
    let smartSpeedLevel: String
    let canCyclePlaybackRate: Bool
    let canAddBookmark: Bool

    init(_ ctx: [String: Any]) {
        songID = ctx["songID"] as? String ?? ""
        title = ctx["title"] as? String ?? ""
        artist = ctx["artist"] as? String ?? ""
        album = ctx["album"] as? String ?? ""
        isPlaying = ctx["isPlaying"] as? Bool ?? false
        isLoading = ctx["isLoading"] as? Bool ?? false
        isLiveStream = ctx["isLiveStream"] as? Bool ?? false
        duration = ctx["duration"] as? Double ?? 0
        currentTime = ctx["currentTime"] as? Double ?? 0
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
        canToggleVoiceBoost = ctx["canToggleVoiceBoost"] as? Bool ?? false
        voiceBoostEnabled = ctx["voiceBoostEnabled"] as? Bool ?? false
        canCycleSmartSpeed = ctx["canCycleSmartSpeed"] as? Bool ?? false
        smartSpeedLevel = ctx["smartSpeedLevel"] as? String ?? "off"
        canCyclePlaybackRate = ctx["canCyclePlaybackRate"] as? Bool ?? false
        canAddBookmark = ctx["canAddBookmark"] as? Bool ?? false
    }
}

extension WatchPlayerStore {
    var offersListeningSpaceControls: Bool {
        !isOfflinePlayback && (canToggleVoiceBoost || canCycleSmartSpeed || canCyclePlaybackRate || canAddBookmark)
    }

    var formattedPlaybackRate: String {
        let rounded = (playbackRate * 100).rounded() / 100
        if abs(rounded - rounded.rounded()) < 0.005 {
            return "\(Int(rounded.rounded()))×"
        }
        let tenths = (rounded * 10).rounded() / 10
        if abs(rounded - tenths) < 0.005 {
            return String(format: "%.1f×", rounded)
        }
        return String(format: "%.2f×", rounded)
    }

    var smartSpeedTitleKey: String {
        switch smartSpeedLevel {
        case "mild": return "ext.watch.smartSpeed.mild"
        case "standard": return "ext.watch.smartSpeed.standard"
        case "strong": return "ext.watch.smartSpeed.strong"
        default: return "ext.watch.smartSpeed.off"
        }
    }

    var smartSpeedIsActive: Bool {
        smartSpeedLevel == "mild" || smartSpeedLevel == "standard" || smartSpeedLevel == "strong"
    }

    func toggleVoiceBoost() {
        guard canToggleVoiceBoost, !isOfflinePlayback else { return }
        guard canSendRealtimeCommand else {
            requestCurrentState()
            return
        }
        WKInterfaceDevice.current().play(.click)
        let previous = voiceBoostEnabled
        voiceBoostEnabled.toggle()
        send(["command": "toggleVoiceBoost"]) { [weak self] in
            self?.voiceBoostEnabled = previous
        }
    }

    func cycleSmartSpeed() {
        guard canCycleSmartSpeed, !isOfflinePlayback else { return }
        guard canSendRealtimeCommand else {
            requestCurrentState()
            return
        }
        WKInterfaceDevice.current().play(.click)
        let previous = smartSpeedLevel
        switch smartSpeedLevel {
        case "off": smartSpeedLevel = "mild"
        case "mild": smartSpeedLevel = "standard"
        case "standard": smartSpeedLevel = "strong"
        default: smartSpeedLevel = "off"
        }
        send(["command": "cycleSmartSpeed"]) { [weak self] in
            self?.smartSpeedLevel = previous
        }
    }

    func cyclePlaybackRate() {
        guard canCyclePlaybackRate, !isOfflinePlayback else { return }
        guard canSendRealtimeCommand else {
            requestCurrentState()
            return
        }
        WKInterfaceDevice.current().play(.click)
        send(["command": "cyclePlaybackRate"])
    }

    func addBookmark() {
        guard canAddBookmark, !isOfflinePlayback else { return }
        guard canSendRealtimeCommand else {
            requestCurrentState()
            return
        }
        WKInterfaceDevice.current().play(.success)
        lastBookmarkAddedAt = Date()
        send(["command": "addBookmark"])
    }
}
