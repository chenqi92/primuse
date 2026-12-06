import Foundation

/// 起播前探播客音频文件(要两个字节看认不认分段、文件多大、跳转到哪个 CDN)的时限与判断。
///
/// 不少节目的音频地址套了好几层下载统计,一层跳一个主机:每一跳都是新的握手,慢网下整条链
/// 要好几秒。时限按「每一跳」算,链还在往前走就接着等,整条链另有总上限;某一跳超时只从这一跳
/// 重试,不从头再跟一遍。播放最多等 `startupWait`,过了就先按没有长度的路子起播,探测在后台
/// 跟完,跟到了再换回分段播放。
public enum PodcastEnclosureProbePolicy {
    /// 一跳(一次请求到拿到响应头)最多等这么久。
    public static let hopTimeout: TimeInterval = 6
    /// 整条链(含重试)的总上限,过了就放弃。
    public static let chainBudget: TimeInterval = 30
    /// 剩余时间少于这个就不再发新的一跳:发了也来不及拿到响应。
    public static let minimumHopTime: TimeInterval = 1
    /// 起播最多等探测这么久;之后探测仍在后台跟完。
    public static let startupWait: TimeInterval = 12
    /// 统计跳转链常见五六层,系统默认的跳转上限是十几层;媒体请求通用的 5 层不够。
    public static let maximumRedirects = 12
    /// 一条链里最多重试几次(网络瞬断、单跳超时)。
    public static let maximumRetries = 1
    /// 重试前的停顿。
    public static let retryDelay: TimeInterval = 0.35
    /// 探到的结果按单集最多记这么久;签名地址的有效期更短就按有效期。
    public static let defaultLifetime: TimeInterval = 30 * 60
    /// 签名地址到期前留出的余量:别拿快过期的地址去起播。
    public static let expiryMargin: TimeInterval = 60

    /// 一次探测的计时。时间由调用方给(单调时钟的秒数),便于测试。
    public struct Budget: Sendable, Equatable {
        public let startedAt: TimeInterval
        public private(set) var redirects = 0
        public private(set) var retries = 0

        public init(startedAt: TimeInterval) {
            self.startedAt = startedAt
        }

        /// 下一跳最多等多久;nil 表示总时限用完了,不再发请求。
        public func hopTimeout(now: TimeInterval) -> TimeInterval? {
            let remaining = PodcastEnclosureProbePolicy.chainBudget - max(0, now - startedAt)
            guard remaining >= PodcastEnclosureProbePolicy.minimumHopTime else { return nil }
            return min(PodcastEnclosureProbePolicy.hopTimeout, remaining)
        }

        /// 记一次跳转;超过上限返回 false。
        public mutating func noteRedirect() -> Bool {
            guard redirects < PodcastEnclosureProbePolicy.maximumRedirects else { return false }
            redirects += 1
            return true
        }

        /// 这一跳失败了要不要原地重试:只重试一次、只对瞬时故障、剩下的时间还够一跳。
        public mutating func allowsRetry(isTransient: Bool, now: TimeInterval) -> Bool {
            guard isTransient, retries < PodcastEnclosureProbePolicy.maximumRetries,
                  hopTimeout(now: now + PodcastEnclosureProbePolicy.retryDelay) != nil else { return false }
            retries += 1
            return true
        }
    }

    /// 一跳的响应说明了什么。
    public enum HopResult: Sendable, Equatable {
        /// 认分段,文件总长 `totalLength`。
        case ranged(totalLength: Int64)
        /// 回了整个文件(或分段响应对不上):当不认分段。
        case wholeFile
        /// 还要往下跳。
        case redirect
        /// 别的状态码:探测失败。
        case failed(statusCode: Int)
    }

    public static func classify(
        statusCode: Int,
        contentRange: String?,
        bodyLength: Int64,
        hasLocation: Bool
    ) -> HopResult {
        switch statusCode {
        case 206:
            guard let total = HTTPRangeProbePolicy.validatedTotalLength(
                contentRange: contentRange,
                contentLength: bodyLength
            ) else { return .wholeFile }
            return .ranged(totalLength: total)
        case 200:
            return .wholeFile
        case 301, 302, 303, 307, 308:
            return hasLocation ? .redirect : .failed(statusCode: statusCode)
        default:
            return .failed(statusCode: statusCode)
        }
    }

    /// 起播没等到、后来才探到的结果:这次起播还没出声、仍是同一次播放、用户没暂停也没在中断里,
    /// 才拿它按分段重新起播;已经在放就不打断,结果留给之后的拖动和重播。
    public static func restartsWithLateProbe(
        supportsRange: Bool,
        totalLength: Int64,
        startIsCurrent: Bool,
        isPlaying: Bool,
        playbackIntended: Bool,
        awaitingInterruptionEnd: Bool
    ) -> Bool {
        supportsRange && totalLength > 0 && startIsCurrent && !isPlaying
            && playbackIntended && !awaitingInterruptionEnd
    }

    /// 探到的结果用到什么时候:默认半小时,最终地址是带有效期的签名地址时提前到有效期前一分钟。
    /// 已经过期(或马上过期)的返回 `probedAt`,即只给这一次起播用、不再复用。
    public static func expiry(of finalURL: URL, probedAt: Date) -> Date {
        let fallback = probedAt.addingTimeInterval(defaultLifetime)
        guard let signed = signedExpiry(of: finalURL) else { return fallback }
        let usable = signed.addingTimeInterval(-expiryMargin)
        return max(probedAt, min(fallback, usable))
    }

    /// 认得的几种签名有效期:`Expires=`/`exp=`(秒级时间戳)、
    /// `X-Amz-Date` + `X-Amz-Expires`、令牌串里的 `exp=`(如 `hdnts=exp=…~acl=…`)。
    static func signedExpiry(of url: URL) -> Date? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        var candidates: [Date] = []
        var amzDate: Date?
        var amzExpires: TimeInterval?
        for item in items {
            guard let value = item.value, !value.isEmpty else { continue }
            switch item.name.lowercased() {
            case "expires", "exp":
                if let date = unixDate(value) { candidates.append(date) }
            case "x-amz-date":
                amzDate = amzTimestamp(value)
            case "x-amz-expires":
                amzExpires = TimeInterval(value)
            default:
                if let date = tokenExpiry(value) { candidates.append(date) }
            }
        }
        if let amzDate, let amzExpires, amzExpires > 0 {
            candidates.append(amzDate.addingTimeInterval(amzExpires))
        }
        return candidates.min()
    }

    private static func unixDate(_ value: String) -> Date? {
        // 十位数的秒级时间戳(2001 年之后、2286 年之前);别把普通数字参数当成有效期。
        guard value.count == 10, let seconds = TimeInterval(value), seconds > 1_000_000_000 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private static func tokenExpiry(_ value: String) -> Date? {
        for part in value.split(whereSeparator: { $0 == "~" || $0 == "&" || $0 == "," }) {
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, pair[0].lowercased() == "exp" else { continue }
            return unixDate(String(pair[1]))
        }
        return nil
    }

    private static func amzTimestamp(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.date(from: value)
    }
}
