import Foundation

/// 「重新读取文件标签」用在一整个文件夹、音乐源或一张专辑上时的规矩。
public enum TagRereadPolicy {
    /// 这个音乐源的文件此刻能不能重新读。
    public enum SourceAnswer: Sendable, Equatable {
        case readable
        /// 歌名、专辑、封面由服务器给(Navidrome、Jellyfin、Plex、DLNA 等)。它们放出来的可能是转码过的流,
        /// 去读它的标签只会把服务器给的盖错;要改就在服务器上改,再扫描一次。
        case tagsComeFromTheServer
        /// 在这台设备上停用了。
        case turnedOff
        /// 离线模式:只放已经下载的,不去连音乐源。
        case offline
    }

    public static func answer(for type: MusicSourceType, isEnabled: Bool, isOffline: Bool) -> SourceAnswer {
        guard type == .local || type.supportsEmbeddedMetadataBackfill else { return .tagsComeFromTheServer }
        guard isEnabled else { return .turnedOff }
        return isOffline ? .offline : .readable
    }

    /// 这一行有没有自己的标签可读。CUE 切出来的几轨共用一个文件;流地址文件(STRM)里只有一个网址。
    public static func hasOwnTags(filePath: String, isCUETrack: Bool) -> Bool {
        !isCUETrack && !Song.isStreamDescriptor(filePath: filePath)
    }

    /// 这么多首以内(一张专辑、选中的几首)同单首的「重新读取」一样点了就读;再多就先说清楚有几首,点头之后才读,
    /// 并且守着「仅在 Wi-Fi 下」。
    public static let immediateLimit = 100

    public static func isLarge(_ songCount: Int) -> Bool { songCount > immediateLimit }

    /// 读着读着 App 没了(不是退到后台、不是暂停)、一首都没往前走,连着这么多次之后,下次打开先停着等用户点继续:
    /// 多半是读到某一首时 App 没了,再自动接着读只会一次次没掉。
    public static let abruptEndsBeforePausing = 2
}

/// 大批重读和自动补读同时有活时,读取位怎么分。
///
/// 先把各自的份留好,不照「对方此刻占着几个」算:谁读完一首都当场把自己的位补上,后醒来的那一边就永远轮不到。
/// 两个位以上,自动补读固定一个,其余归重读;只有一个位(放着歌读远端、低电量、机身发热)时一首一首轮着来。
/// 读几个小时的重读和刚扫进来的新歌,谁都不会一直等着。
public struct TagRereadSlotShare: Sendable, Equatable {
    /// 只有一个位时,下一首归自动补读。先给重读:那是用户刚点的。
    private var isAutomaticTurn = false

    public init() {}

    /// 自动补读读完了一首。
    public mutating func automaticReadOne() { isAutomaticTurn = false }
    /// 重读读完了一首。
    public mutating func rereadReadOne() { isAutomaticTurn = true }

    /// 自动补读此刻最多能用几个。`slots` 是两边合起来的。
    public func automaticWorkers(slots: Int, rereadsInFlight: Int) -> Int {
        guard slots > 1 || isAutomaticTurn else { return 0 }
        return min(1, max(0, slots - rereadsInFlight))
    }

    /// 重读此刻最多能用几个。`othersInFlight` 是别的音乐源上的重读正占着的。
    public func rereadWorkers(slots: Int, automaticInFlight: Int, othersInFlight: Int = 0) -> Int {
        guard slots > 1 || !isAutomaticTurn else { return 0 }
        let automatic = slots > 1 ? max(1, automaticInFlight) : automaticInFlight
        return max(0, slots - automatic - othersInFlight)
    }
}

/// 大批重读中途音乐源连不上:连着几首都连不上就停下来等,隔一阵再试,不把剩下的几万首一首首试成「失败」。
public struct TagRereadOutage: Sendable, Equatable {
    static let failuresBeforeWaiting = 3
    static let attemptsPerSong = 4
    static let waits: [TimeInterval] = [15, 30, 60, 120, 300, 600]

    private var consecutiveFailures = 0
    private var waitsTaken = 0
    /// 手上这一段里因为连不上放回去过的,各试过几次。
    private var attempts: [String: Int] = [:]

    public init() {}

    public var shouldWait: Bool { consecutiveFailures >= Self.failuresBeforeWaiting }

    /// 这一首因为连不上没读成。返回 true 的记「失败」:等过、试过几次还是断,多半是这个文件的问题(有的服务器读到
    /// 某个坏文件就断开),不让它一直拦着后面的歌。返回 false 的放回去,等会儿再读。
    public mutating func noteUnreachable(_ songID: String) -> Bool {
        consecutiveFailures += 1
        let tried = (attempts[songID] ?? 0) + 1
        let givesUp = tried >= Self.attemptsPerSong
        attempts[songID] = givesUp ? nil : tried
        return givesUp
    }

    /// 音乐源答得吃力(超时、网关报 5xx):这一首已经记了失败,不再重试,但连着几首都这样也先停一停。
    public mutating func noteStumble() { consecutiveFailures += 1 }

    /// 这一首读到了(里面没有标签也算):音乐源是通的。
    public mutating func noteReached(_ songID: String) {
        attempts[songID] = nil
        consecutiveFailures = 0
        waitsTaken = 0
    }

    /// 这一次等多久。等完接着试,头一首还连不上就再等,一次比一次久。
    public mutating func beginWait() -> TimeInterval {
        let wait = Self.waits[min(waitsTaken, Self.waits.count - 1)]
        waitsTaken += 1
        consecutiveFailures = Self.failuresBeforeWaiting - 1
        return wait
    }
}
