import Foundation
import GRDB
import Network

/// 往服务端曲库源回报播放(「正在播放」与「已播放」)的公共规则,手机、Mac、电视共用。
public enum ServerPlaybackReportPolicy {
    /// 这类源能把一次「已播放」记进服务器(播放次数、最近播放、播放记录)。
    public static func supportsPlayedReport(_ type: MusicSourceType) -> Bool {
        if type.isSubsonicFamily { return true }
        switch type {
        case .songloft, .fnMusic, .daoliyu, .jellyfin, .emby, .plex:
            return true
        default:
            return false
        }
    }

    /// 这类源有不计次数的「正在播放」。
    ///
    /// Jellyfin / Emby 收到开始播放(`/Sessions/Playing`)时自己就把播放次数加一、改最近播放时间,
    /// 再报「已播放」会算两次;Plex 的进度回报(`/:/timeline`)要一直报下去,只报开头会在
    /// 服务器上留下一个停在 0 秒的播放会话。这三家只报「已播放」。
    public static func supportsNowPlayingReport(_ type: MusicSourceType) -> Bool {
        type.isSubsonicFamily || type == .songloft
    }

    /// 有声内容（有声书、评书、讲座）在这类源上只在这个文件听完时报「已播放」。
    /// Jellyfin / Emby / Plex 把条目标成已播放会清掉它的续播位置；照音乐「听够一半或 4 分钟」算，
    /// 单文件的有声书听几分钟就成了整本听过。
    public static func reportsSpokenWordOnlyWhenFinished(_ type: MusicSourceType) -> Bool {
        switch type {
        case .jellyfin, .emby, .plex: return true
        default: return false
        }
    }

    /// 这一刻该不该向这个源报。音乐看「向服务器回传音乐播放记录」开关；有声内容一律回传，
    /// 不看开关（Audiobookshelf、Ting Reader 另有进度同步，不在这里）。
    public static func reports(
        _ moment: ServerPlaybackReportMoment,
        sourceType: MusicSourceType,
        isSpokenWord: Bool,
        musicReportingEnabled: Bool
    ) -> Bool {
        guard supportsPlayedReport(sourceType) else { return false }
        if moment == .started, !supportsNowPlayingReport(sourceType) { return false }
        guard isSpokenWord else { return musicReportingEnabled && moment != .finished }
        if reportsSpokenWordOnlyWhenFinished(sourceType) { return moment == .finished }
        return moment != .finished
    }
}

/// 一次播放回报发生在哪一刻。
public enum ServerPlaybackReportMoment: Sendable, Equatable {
    /// 开始播放：「正在播放」。
    case started
    /// 听够了计入规则（`ListenCountRule`）：「已播放」。
    case listenedEnough
    /// 有声内容的这个文件在本机放到了结尾。
    case finished
}

/// 一首歌听够多少才算「听过」。服务器回传与 Last.fm / ListenBrainz 都按它，本机听歌记录可选跟随。
///
/// 默认听够一半、长歌听满 4 分钟也算，即 Last.fm 的提交规矩；支持自定义比例、自定义时长阈值
/// 与「先达到任一 / 同时满足」匹配方式。不给 100%（淡入淡出、无缝衔接会让结尾几秒判不准）。
public struct ListenCountRule: Codable, Equatable, Sendable {
    public enum ThresholdMatchMode: String, Codable, Equatable, Sendable, CaseIterable {
        /// 达到比例阈值或时长阈值中的任意一个即计入。
        case whicheverComesFirst
        /// 同时满足比例阈值与时长阈值才计入（受曲目总时长封顶）。
        case bothRequired
    }

    public static let defaultPercent = 50
    public static let percentChoices = [10, 25, 35, 50, 60, 70, 80, 90]
    public static let secondsCapChoices = [30, 60, 120, 180, 240]
    public static let minimumPercent = 10
    public static let maximumPercent = 90
    public static let minimumCustomSeconds = 30
    public static let maximumCustomSeconds = 600
    /// 「长歌听满这么久也算」的默认时长。
    public static let longTrackSeconds: TimeInterval = 240
    /// 短于这个长度的歌不算。
    public static let minimumTrackSeconds: TimeInterval = 30
    public static let `default` = ListenCountRule()

    public var percent: Int
    public var countsAfterFourMinutes: Bool
    /// 自定义时长阈值（秒）；`nil` 表示沿用默认 240 秒（4 分钟）。仅在 `countsAfterFourMinutes == true` 时生效。
    public var customSecondsThreshold: Int?
    /// 同时启用比例和时长阈值时的判定方式。
    public var thresholdMatchMode: ThresholdMatchMode

    public init(
        percent: Int = 50,
        countsAfterFourMinutes: Bool = true,
        customSecondsThreshold: Int? = nil,
        thresholdMatchMode: ThresholdMatchMode = .whicheverComesFirst
    ) {
        self.percent = percent
        self.countsAfterFourMinutes = countsAfterFourMinutes
        self.customSecondsThreshold = customSecondsThreshold
        self.thresholdMatchMode = thresholdMatchMode
    }

    private enum CodingKeys: String, CodingKey {
        case percent
        case countsAfterFourMinutes
        case customSecondsThreshold
        case thresholdMatchMode
    }

    /// 缺哪项按默认补：它跟别的设置存在一起，解不开会连累整份设置回到默认。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        percent = (try? container.decodeIfPresent(Int.self, forKey: .percent)) ?? Self.defaultPercent
        countsAfterFourMinutes = (try? container.decodeIfPresent(Bool.self, forKey: .countsAfterFourMinutes)) ?? true
        customSecondsThreshold = try? container.decodeIfPresent(Int.self, forKey: .customSecondsThreshold)
        thresholdMatchMode = (try? container.decodeIfPresent(ThresholdMatchMode.self, forKey: .thresholdMatchMode))
            ?? .whicheverComesFirst
    }

    /// 实际生效的比例：存下来的值超出可选范围时拉回 10–90。
    public var effectivePercent: Int {
        min(max(percent, Self.minimumPercent), Self.maximumPercent)
    }

    /// 实际生效的时长阈值（秒）；关闭时长阈值时返回 `nil`。
    public var effectiveSecondsThreshold: TimeInterval? {
        guard countsAfterFourMinutes else { return nil }
        guard let custom = customSecondsThreshold else { return Self.longTrackSeconds }
        return TimeInterval(min(max(custom, Self.minimumCustomSeconds), Self.maximumCustomSeconds))
    }

    /// 设置页选单对应的整数秒值（未自定义时为 240）。
    public var effectiveSecondsChoice: Int {
        Int(effectiveSecondsThreshold ?? Self.longTrackSeconds)
    }

    /// 这首歌要实听多少秒才算听过。时长不明或短于 30 秒的歌返回 nil：这首不算。
    public func requiredListenSeconds(forDuration duration: TimeInterval) -> TimeInterval? {
        guard duration.isFinite, duration >= Self.minimumTrackSeconds else { return nil }
        let byRatio = duration * Double(effectivePercent) / 100
        guard let byTime = effectiveSecondsThreshold else { return byRatio }
        switch thresholdMatchMode {
        case .whicheverComesFirst:
            return min(byRatio, byTime)
        case .bothRequired:
            return min(duration, max(byRatio, byTime))
        }
    }

    /// 本机听歌记录记不记这一次。总要听满 `minimumListenSeconds`；`followsRule` 打开时还要过这条规则，
    /// 时长不明（还没读出来）的歌只看前一条。
    public func recordsLocalListen(
        listenedSeconds: TimeInterval,
        duration: TimeInterval,
        followsRule: Bool,
        minimumListenSeconds: TimeInterval
    ) -> Bool {
        guard listenedSeconds.isFinite, listenedSeconds >= minimumListenSeconds else { return false }
        guard followsRule, let required = requiredListenSeconds(forDuration: duration) else { return true }
        return listenedSeconds >= required
    }
}

// MARK: - 请求

/// Subsonic `scrobble` 的参数。`time` 只跟「已播放」走:补报时服务器按它记播放时间,
/// 「正在播放」不进播放记录,不带。
public enum SubsonicScrobbleRequest {
    public static func queryItems(songID: String, submission: Bool, playedAt: Date) -> [URLQueryItem] {
        var items = [
            URLQueryItem(name: "id", value: songID),
            URLQueryItem(name: "submission", value: submission ? "true" : "false"),
        ]
        if submission {
            items.append(URLQueryItem(
                name: "time",
                value: String(ServerPlaybackReportTime.millisecondsSince1970(playedAt))
            ))
        }
        return items
    }
}

/// Jellyfin / Emby / Plex 记一次「已播放」的请求(路径相对服务器根地址)。
public struct MediaServerPlaybackReportRequest: Equatable, Sendable {
    public let method: String
    public let path: String
    public let queryItems: [URLQueryItem]

    public init(method: String, path: String, queryItems: [URLQueryItem]) {
        self.method = method
        self.path = path
        self.queryItems = queryItems
    }

    /// Jellyfin:播放次数加一,最近播放时间记成 `playedAt`。不带播放时间时服务器只把歌标成
    /// 已播放,次数不会往上加。旧路径 Jellyfin 10.9 起标成过时但一直留着,收藏也走同一组旧路径。
    public static func jellyfinPlayed(userID: String, itemID: String, playedAt: Date) -> Self {
        Self(
            method: "POST",
            path: "/Users/\(userID)/PlayedItems/\(itemID)",
            queryItems: [URLQueryItem(name: "datePlayed", value: ServerPlaybackReportTime.iso8601(playedAt))]
        )
    }

    /// Jellyfin 10.9 起的新路径。旧路径哪天被拿掉(回 404)时退到这里。
    public static func jellyfinUserPlayedItem(userID: String, itemID: String, playedAt: Date) -> Self {
        Self(
            method: "POST",
            path: "/UserPlayedItems/\(itemID)",
            queryItems: [
                URLQueryItem(name: "userId", value: userID),
                URLQueryItem(name: "datePlayed", value: ServerPlaybackReportTime.iso8601(playedAt)),
            ]
        )
    }

    /// Emby:同 Jellyfin,但播放时间只认 `yyyyMMddHHmmss`(UTC),写成 ISO 8601 服务器解析报错。
    public static func embyPlayed(userID: String, itemID: String, playedAt: Date) -> Self {
        Self(
            method: "POST",
            path: "/Users/\(userID)/PlayedItems/\(itemID)",
            queryItems: [URLQueryItem(name: "DatePlayed", value: ServerPlaybackReportTime.embyCompact(playedAt))]
        )
    }

    /// Plex:标成已播放,播放次数加一、最近播放记成现在。没有带播放时间的写法。和 `/:/rate`
    /// 不同,Plex 自己的客户端发这个用 GET。
    public static func plexScrobble(ratingKey: String) -> Self {
        Self(
            method: "GET",
            path: "/:/scrobble",
            queryItems: [
                URLQueryItem(name: "key", value: ratingKey),
                URLQueryItem(name: "identifier", value: "com.plexapp.plugins.library"),
            ]
        )
    }
}

/// 各家服务器认的播放时间写法,一律按 UTC。
public enum ServerPlaybackReportTime {
    public static func millisecondsSince1970(_ date: Date) -> Int64 {
        let milliseconds = (date.timeIntervalSince1970 * 1_000).rounded(.down)
        guard milliseconds.isFinite else { return 0 }
        return Int64(max(0, min(milliseconds, Double(Int64.max / 2))))
    }

    /// `2026-11-14T08:30:00Z`。不带小数秒:每个版本都认这种。
    public static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    /// `20261114083000`。
    public static func embyCompact(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss"
        return formatter.string(from: date)
    }
}

// MARK: - 没送到的回报

/// 回报没送到以后怎么办。
public enum ServerPlaybackReportFailureDisposition: String, Sendable, Equatable {
    /// 断网、连不上、超时、服务器暂时出错:留着,过一会儿再送。
    case retryLater
    /// 认证被拒、这首对不上号、服务器不认这个请求:再送一次也一样,丢掉。
    case drop
}

public enum ServerPlaybackReportFailurePolicy {
    /// 服务器回了这个状态。401/403 是认证被拒,其余 4xx 除了 408(超时)和 429(太频繁)
    /// 都是请求本身不对,丢掉;5xx 是服务器一时出错,留着。
    public static func disposition(httpStatus status: Int) -> ServerPlaybackReportFailureDisposition {
        if status == 408 || status == 429 || status >= 500 { return .retryLater }
        return .drop
    }

    /// 请求没拿到回应。只有地址本身不对、要用户处理认证或系统禁止的才丢,
    /// 其余(没网、连不上、超时、连接断了、证书一时验不过)都等下次。
    public static func disposition(urlErrorCode code: Int) -> ServerPlaybackReportFailureDisposition {
        switch URLError.Code(rawValue: code) {
        case .badURL, .unsupportedURL, .userAuthenticationRequired,
             .userCancelledAuthentication, .appTransportSecurityRequiresSecureConnection:
            return .drop
        default:
            return .retryLater
        }
    }
}

/// 一次没送到的「已播放」。「正在播放」只表示当下,从来不留。
public struct PendingServerPlaybackReport: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let sourceID: String
    /// 只用于日志。
    public let songID: String
    /// 连接器认的那条路径(`Song.filePath`)。
    public let songPath: String
    /// 听满的那一刻;补报时原样带给服务器。
    public let playedAt: Date
    /// 同一个源别的回报送得到、这一条却没送到的次数。
    public var failedAttempts: Int

    public init(
        id: UUID = UUID(),
        sourceID: String,
        songID: String,
        songPath: String,
        playedAt: Date,
        failedAttempts: Int = 0
    ) {
        self.id = id
        self.sourceID = sourceID
        self.songID = songID
        self.songPath = songPath
        self.playedAt = playedAt
        self.failedAttempts = failedAttempts
    }
}

/// 一个源要补报的那一批,最早听的在前。
public struct PendingServerPlaybackReportBatch: Equatable, Sendable {
    public let sourceID: String
    public let reports: [PendingServerPlaybackReport]
}

/// 待补报队列的规则:留多久、留多少、按什么顺序送、什么时候放弃。
public enum PendingServerPlaybackReportQueuePolicy {
    /// 最多留这么多条,满了丢最早听的。
    public static let maximumEntries = 500
    /// 一个月前听的就不补了。
    public static let retention: TimeInterval = 30 * 24 * 60 * 60
    /// 播放时间比现在晚这么多的是改过系统时间留下的,不送。
    public static let futureTolerance: TimeInterval = 24 * 60 * 60
    /// 同一个源明明连得上,这一条却连着这么多次没送到(比如服务器只对这一首回 500),就放弃,
    /// 不让它一直卡在这个源的队头。源本身连不上时不计数,只按 `retention` 过期。
    public static let maximumFailedAttempts = 8

    public static func isExpired(_ report: PendingServerPlaybackReport, now: Date) -> Bool {
        let age = now.timeIntervalSince(report.playedAt)
        return age > retention || age < -futureTolerance
    }

    /// 去掉过期的和重复的,按播放时间从早到晚排好,超出上限时只留最近的。
    public static func retained(_ entries: [PendingServerPlaybackReport], now: Date) -> [PendingServerPlaybackReport] {
        var seen = Set<UUID>()
        let kept = entries.filter { report in
            !isExpired(report, now: now) && seen.insert(report.id).inserted
        }
        let ordered = kept.enumerated().sorted { lhs, rhs in
            if lhs.element.playedAt != rhs.element.playedAt {
                return lhs.element.playedAt < rhs.element.playedAt
            }
            return lhs.offset < rhs.offset
        }.map { $0.element }
        return Array(ordered.suffix(maximumEntries))
    }

    public static func adding(
        _ report: PendingServerPlaybackReport,
        to entries: [PendingServerPlaybackReport],
        now: Date
    ) -> [PendingServerPlaybackReport] {
        retained(entries + [report], now: now)
    }

    /// 一次没送到以后的这一条:丢掉时返回 nil。`sourceReachable` 表示同一个源刚有别的回报送到。
    public static func afterFailure(
        _ report: PendingServerPlaybackReport,
        disposition: ServerPlaybackReportFailureDisposition,
        sourceReachable: Bool
    ) -> PendingServerPlaybackReport? {
        guard disposition == .retryLater else { return nil }
        guard sourceReachable else { return report }
        var updated = report
        updated.failedAttempts += 1
        return updated.failedAttempts >= maximumFailedAttempts ? nil : updated
    }

    /// 按源分批:先送最早有记录的那个源,每个源里从最早听的开始送。
    public static func deliveryPlan(_ entries: [PendingServerPlaybackReport]) -> [PendingServerPlaybackReportBatch] {
        var order: [String] = []
        var bySource: [String: [PendingServerPlaybackReport]] = [:]
        let ordered = entries.enumerated().sorted { lhs, rhs in
            if lhs.element.playedAt != rhs.element.playedAt {
                return lhs.element.playedAt < rhs.element.playedAt
            }
            return lhs.offset < rhs.offset
        }.map { $0.element }
        for report in ordered {
            if bySource[report.sourceID] == nil { order.append(report.sourceID) }
            bySource[report.sourceID, default: []].append(report)
        }
        return order.map { PendingServerPlaybackReportBatch(sourceID: $0, reports: bySource[$0] ?? []) }
    }
}
