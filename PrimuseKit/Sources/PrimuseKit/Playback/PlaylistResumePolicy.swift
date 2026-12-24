import Foundation

/// 一张歌单听到哪了：哪一首、这首放到第几秒。只记在这台设备上，按歌单 id 存（`PlaylistResumeLedger`）。
public struct PlaylistResumePoint: Codable, Equatable, Sendable {
    public let playlistID: String
    public var songID: String
    /// 这首放到第几秒。
    public var position: Double
    /// 这首多长，0 是不知道。
    public var duration: Double
    public var updatedAt: Date

    public init(playlistID: String, songID: String, position: Double = 0, duration: Double = 0, updatedAt: Date = Date()) {
        self.playlistID = playlistID
        self.songID = songID
        self.position = position
        self.duration = duration
        self.updatedAt = updatedAt
    }
}

/// 打开歌单时要不要提议「继续播放 / 从头播放」、定位到哪一行，继续时从第几秒开始。
public enum PlaylistResumePolicy {
    /// 一首放了不到这么多秒，继续时从这首的开头放，提示里也不写时间。
    public static let minimumPosition: Double = 10
    /// 离一首的结尾不到这么多秒时停下的，继续时也从这首的开头放：接着放只剩个尾巴。
    public static let endMargin: Double = 10
    /// 最多记最近这么多张歌单。
    public static let capacity = 60
    /// 放着的时候隔这么久才写一次位置；暂停、换歌、退后台时立刻写。
    public static let saveInterval: TimeInterval = 15
    /// App 在后台放着歌时隔这么久：没有人在看，只防着被系统结束。
    public static let backgroundSaveInterval: TimeInterval = 60

    /// 继续播放时这首从第几秒开始，0 是从这首的开头。
    public static func startPosition(_ point: PlaylistResumePoint) -> Double {
        let position = point.position.isFinite ? point.position : 0
        guard position >= minimumPosition else { return 0 }
        if point.duration.isFinite, point.duration > 0, position > point.duration - endMargin { return 0 }
        return position
    }

    public struct Offer: Equatable, Sendable {
        public let songID: String
        /// 这首在眼前这一列里排第几，从 0 数（同一首出现几次时取第一次）。
        public let index: Int
        /// 继续播放时从第几秒开始，0 是从这首的开头。
        public let position: Double
        /// 要不要显示「继续播放 / 从头播放」的提示。播放器正停在这一首上时只定位到这一行，不再问。
        public let prompts: Bool

        public init(songID: String, index: Int, position: Double, prompts: Bool) {
            self.songID = songID
            self.index = index
            self.position = position
            self.prompts = prompts
        }
    }

    /// 打开歌单时的提议。`songIDs` 是眼前这一列（可以有重复），`currentSongID` 是播放器此刻停着的那首。
    /// 上次的那首已经不在这一列里、或者上次刚从第一首的开头放起，就没有可接着听的地方。
    public static func offer(point: PlaylistResumePoint?, songIDs: [String], currentSongID: String?) -> Offer? {
        guard let point, let index = songIDs.firstIndex(of: point.songID) else { return nil }
        let position = startPosition(point)
        guard index > 0 || position > 0 else { return nil }
        return Offer(songID: point.songID, index: index, position: position, prompts: currentSongID != point.songID)
    }
}
