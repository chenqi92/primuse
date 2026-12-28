import Foundation
import PrimuseKit

// MARK: - Tier4: 普通源的自动在线歌词兜底
//
// iOS / macOS 的 LyricsLoader(Tier4)与 Apple TV 播放时的在线歌词兜底共用这两样:
// 什么时候允许自动去问(开关 + 有能用的歌词源),以及同一首歌多久问一次。

/// 合并同一首歌的并发查询；取得歌词后冷却 6 小时，失败后允许短暂等待再试。手动刮削不经过这里。
actor AutomaticOnlineLyricsLedger {
    static let shared = AutomaticOnlineLyricsLedger()

    private static let cooldown: TimeInterval = 6 * 60 * 60
    private static let unsuccessfulCooldown: TimeInterval = 60
    private static let pruneThreshold = 2048

    private var lastAttempt: [String: Date] = [:]
    private var inFlight: [String: (token: UUID, task: Task<[LyricLine]?, Never>)] = [:]

    /// 导入文件没有内嵌歌词时，发起查询的播放页可能已经退出。
    /// 写入也归同一份共享任务，避免取到了歌词却只留下六小时的冷却记录。
    func appleMusicFallbackLyrics(
        songID: String,
        store: MetadataAssetStore = .shared,
        fetch: @escaping @Sendable () async -> [LyricLine]?
    ) async -> [LyricLine]? {
        guard !Task.isCancelled else { return nil }
        let lines = await serverFallbackLyrics(songID: songID) {
            guard let online = await fetch(), !online.isEmpty else { return nil }
            if await store.replaceLyricsIfUnchanged(
                online, forSongID: songID, expectedFingerprint: nil, force: false, preservingSelection: true
            ) {
                return online
            }
            guard await !store.hasUserClearedLyrics(forSongID: songID) else { return nil }
            return await store.cachedLyrics(forSongID: songID)
        }
        return Task.isCancelled ? nil : lines
    }

    /// 服务端源确认没有歌词后的在线兜底：播放页、锁屏、小组件、手表各自加载同一首歌时，
    /// 同一时间只问一轮，后到的等着用同一份结果；空结果不锁住后续 6 小时的查询。
    /// 问到的歌词由调用方写进缓存，之后的加载在缓存那一层就命中了。
    func serverFallbackLyrics(
        songID: String,
        now: Date = Date(),
        fetch: @escaping @Sendable () async -> [LyricLine]?
    ) async -> [LyricLine]? {
        if let running = inFlight[songID] { return await running.task.value }
        guard shouldAttempt(songID: songID, now: now) else { return nil }
        let token = UUID()
        let task = Task { await fetch() }
        inFlight[songID] = (token, task)
        let result = await task.value
        if inFlight[songID]?.token == token {
            inFlight[songID] = nil
            if result?.isEmpty != false {
                lastAttempt[songID] = now.addingTimeInterval(Self.unsuccessfulCooldown - Self.cooldown)
            }
        }
        return result
    }

    /// 最近 6 小时没问过就登记并返回 true；问过返回 false。
    func shouldAttempt(songID: String, now: Date = Date()) -> Bool {
        if let previous = lastAttempt[songID],
           now.timeIntervalSince(previous) < Self.cooldown {
            return false
        }
        lastAttempt[songID] = now
        if lastAttempt.count > Self.pruneThreshold {
            lastAttempt = lastAttempt.filter { now.timeIntervalSince($0.value) < Self.cooldown }
        }
        return true
    }
}

// MARK: - Tier3: 源里确认没有同名歌词 / 文字稿

/// 播放页每次展开都会重新加载歌词。源里确认没有同名歌词文件（文件不存在、空文件、
/// 读不出文字）的那一首，30 分钟内不再去源里取：没有文字稿的有声书每点开一次播放页
/// 就对 NAS 打一个 404，既白跑网络，结果回来时又要重画整页。
/// 只记确定的「没有」，连不上、超时这类不记。键里带着扫描记下的歌词文件名，
/// 重扫找到了歌词，键也就换了；刮削、编辑写进缓存的歌词在这一层之前就命中了。
actor LyricsSidecarMissLedger {
    static let shared = LyricsSidecarMissLedger()

    private static let lifetime: TimeInterval = 30 * 60
    private static let pruneThreshold = 512

    private var misses: [String: Date] = [:]

    func isRecentMiss(_ key: String) -> Bool {
        guard let recorded = misses[key] else { return false }
        if Date().timeIntervalSince(recorded) < Self.lifetime { return true }
        misses[key] = nil
        return false
    }

    func recordMiss(_ key: String) {
        let now = Date()
        misses[key] = now
        if misses.count > Self.pruneThreshold {
            misses = misses.filter { now.timeIntervalSince($0.value) < Self.lifetime }
        }
    }
}

/// 自动在线歌词的开关与来源门槛：「找不到歌词时自动在线获取」关着、或者没有一个
/// 能用的歌词源时，一律不发请求。
enum AutomaticOnlineLyricsGate {
    static func allowsAutomaticFetch(settings: ScraperSettings) -> Bool {
        guard settings.autoFetchOnlineLyrics else { return false }
        let hasLyricsServers = !LyricsAPIServerSettings.load().servers.isEmpty
        let hasOpenSubsonicTargets = OpenSubsonicScraperTargetResolver.hasUsableTargets()
        return settings.enabledSources.contains { config in
            guard config.type.supportsLyrics else { return false }
            // 歌词服务器源开着但一个地址都没填，等于没有。
            if config.type == .lyricsServer { return hasLyricsServers }
            if config.type == .openSubsonic { return hasOpenSubsonicTargets }
            return true
        }
    }
}

/// 自动在线封面兜底（如 DLNA/OpenHome 接收端）的开关与网络门槛：
/// 离线模式、禁止自动联网、封面字段规则为跳过、或没有用户显式启用的封面刮削源时，一律不发请求。
enum AutomaticOnlineArtworkGate {
    static func allowsAutomaticFetch(
        settings: ScraperSettings,
        isGlobalOfflineMode: Bool,
        allowsAutomaticInternetRequests: Bool,
        hasOpenSubsonicTargets: Bool = OpenSubsonicScraperTargetResolver.hasUsableTargets()
    ) -> Bool {
        guard allowsAutomaticInternetRequests, !isGlobalOfflineMode else { return false }
        guard settings.fieldRules.request(parts: .cover, overwriteByDefault: false).fields.contains(.cover) else {
            return false
        }
        return settings.enabledSources.contains { config in
            guard config.type.supportsCover, !config.type.isEnabledByDefault else { return false }
            if config.type == .openSubsonic { return hasOpenSubsonicTargets }
            return true
        }
    }
}
