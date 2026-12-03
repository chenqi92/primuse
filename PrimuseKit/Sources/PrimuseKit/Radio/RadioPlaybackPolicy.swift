import Foundation
import Observation

/// 直播电台连接失败时是否值得自动重连的分类策略。
/// 瞬时网络错误（超时、断网、DNS/主机暂时不可达等）应触发指数退避重连；
/// 永久性配置错误（无效地址、TLS 拒绝、媒体格式不受支持等）不应死循环重连。
public enum RadioReconnectPolicy {
    private static let transientURLErrorCodes: Set<Int> = [
        NSURLErrorTimedOut,
        NSURLErrorCannotFindHost,
        NSURLErrorCannotConnectToHost,
        NSURLErrorNetworkConnectionLost,
        NSURLErrorDNSLookupFailed,
        NSURLErrorResourceUnavailable,
        NSURLErrorNotConnectedToInternet,
        NSURLErrorCallIsActive,
        NSURLErrorDataNotAllowed,
        NSURLErrorInternationalRoamingOff,
    ]

    public static func shouldReconnect(errorDomain: String, errorCode: Int) -> Bool {
        errorDomain == NSURLErrorDomain && transientURLErrorCodes.contains(errorCode)
    }

    public static func shouldReconnect(error: Error?) -> Bool {
        guard let error else { return false }
        let nsError = error as NSError
        if shouldReconnect(errorDomain: nsError.domain, errorCode: nsError.code) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return shouldReconnect(errorDomain: underlying.domain, errorCode: underlying.code)
        }
        return false
    }
}

/// 编辑电台时决定流格式与码率：只有流地址未变时才沿用旧值，换了新流地址就重新推断格式并清空旧码率。
public enum RadioStationStreamCharacteristicsPolicy {
    public struct Characteristics: Equatable, Sendable {
        public let streamFormat: RadioStreamFormat
        public let bitRate: Int?

        public init(streamFormat: RadioStreamFormat, bitRate: Int?) {
            self.streamFormat = streamFormat
            self.bitRate = bitRate
        }
    }

    public static func resolve(
        streamURL: URL,
        previousStation: RadioStation?
    ) -> Characteristics {
        if let previousStation, previousStation.streamURL == streamURL.absoluteString {
            return Characteristics(
                streamFormat: previousStation.streamFormat,
                bitRate: previousStation.bitRate
            )
        }
        return Characteristics(
            streamFormat: RadioStreamFormat.inferred(from: streamURL),
            bitRate: nil
        )
    }
}

/// 电台实时元数据更新时的封面解析：换了新曲目且新元数据未带封面时清空旧图，回退到台标；
/// 同一首歌重复推送或无标题更新时沿用当前封面。
public enum RadioLiveMetadataPolicy {
    public static func resolvedArtworkURL(
        incoming: RadioLiveMetadata,
        previousTitle: RadioStreamTitle?,
        previousArtworkURL: String?
    ) -> String? {
        if let artwork = incoming.artworkURL {
            return artwork
        }
        guard let incomingTitle = incoming.title else {
            return previousArtworkURL
        }
        return RadioStreamTitleParser.isSameTrack(previousTitle, incomingTitle)
            ? previousArtworkURL
            : nil
    }
}

/// 直播电台链路路由策略：决定走本地 PCM 解码（经 AudioEngine 复用语音增强 DSP）还是原生 AVPlayer。
/// HLS 清单始终走 AVPlayer；FLAC / Ogg / Opus 始终走本地解码；普通 MP3/AAC HTTP 流仅在用户
/// 为当前电台显式开启语音增强且处于音效模式时切入本地解码，默认沿用低功耗原生 AVPlayer。
public enum RadioTransportRoutingPolicy {
    public static func supportsVoiceEnhancement(
        stationFormat: RadioStreamFormat,
        resolvedURL: URL?,
        activeFormat: RadioStreamFormat,
        outputAllowsEffects: Bool
    ) -> Bool {
        guard outputAllowsEffects else { return false }
        let inferred = resolvedURL.map { RadioStreamFormat.inferred(from: $0) }
        return stationFormat != .hls && inferred != .hls && activeFormat != .hls
    }

    public static func prefersDecodedTransport(
        stationFormat: RadioStreamFormat,
        resolvedURL: URL,
        voiceEnhancementActive: Bool,
        outputAllowsEffects: Bool
    ) -> Bool {
        let inferred = RadioStreamFormat.inferred(from: resolvedURL)
        if stationFormat == .hls || inferred == .hls {
            return false
        }
        if stationFormat == .flac || inferred == .flac {
            return true
        }
        let ext = resolvedURL.pathExtension.lowercased()
        if ext == "ogg" || ext == "oga" || ext == "opus" {
            return true
        }
        return outputAllowsEffects && voiceEnhancementActive
    }
}

/// 直播电台卡顿看门狗与网络恢复即时重连策略：
/// - 原生 AVPlayer 长时间停留在缓冲/无声状态时，由看门狗超时后交回重连状态机；
/// - 断网后进入指数退避等待期间，一旦网络路径恢复可达，立刻跳过剩余退避时间重连。
public enum RadioStallWatchdogPolicy {
    public static let stallTimeoutSeconds: TimeInterval = 18

    public static func shouldTriggerImmediateReconnectOnNetworkReachability(
        isLiveRadio: Bool,
        isNetworkReachable: Bool,
        playbackIntended: Bool,
        awaitingInterruptionEnd: Bool,
        hasPendingReconnect: Bool,
        isPlaying: Bool
    ) -> Bool {
        guard isLiveRadio, isNetworkReachable, playbackIntended, !awaitingInterruptionEnd else {
            return false
        }
        return hasPendingReconnect || !isPlaying
    }
}

/// 按电台保存语音增强开关（所有既有与新建电台默认关闭，仅在用户主动切换时持久化）。
@MainActor
@Observable
public final class RadioVoiceEnhancementPreferences {
    public private(set) var revision = 0
    private var enabledStationIDs: Set<String>
    @ObservationIgnored private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.stringArray(forKey: Self.storageKey) ?? []
        self.enabledStationIDs = Set(stored.filter { !$0.isEmpty })
    }
}

extension RadioVoiceEnhancementPreferences {
    public static let shared = RadioVoiceEnhancementPreferences()
    public static let didChange = Notification.Name("primuse.radioVoiceEnhancementDidChange")
    public static let storageKey = "primuse.radio.voiceEnhancementStationIDs.v1"

    public func isEnabled(forStationID stationID: String) -> Bool {
        guard !stationID.isEmpty else { return false }
        return enabledStationIDs.contains(stationID)
    }

    public func setEnabled(_ enabled: Bool, forStationID stationID: String) {
        guard !stationID.isEmpty else { return }
        let changed: Bool
        if enabled {
            changed = enabledStationIDs.insert(stationID).inserted
        } else {
            changed = enabledStationIDs.remove(stationID) != nil
        }
        guard changed else { return }
        persist()
    }

    @discardableResult
    public func toggle(forStationID stationID: String) -> Bool {
        guard !stationID.isEmpty else { return false }
        let target = !enabledStationIDs.contains(stationID)
        setEnabled(target, forStationID: stationID)
        return target
    }

    public func clear(stationIDs: [String]) {
        var removedAny = false
        for stationID in stationIDs where enabledStationIDs.remove(stationID) != nil {
            removedAny = true
        }
        guard removedAny else { return }
        persist()
    }

    private func persist() {
        revision &+= 1
        if enabledStationIDs.isEmpty {
            defaults.removeObject(forKey: Self.storageKey)
        } else {
            defaults.set(enabledStationIDs.sorted(), forKey: Self.storageKey)
        }
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}
