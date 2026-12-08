import Foundation

/// 播放时检查歌词对不对得上（播放页的 `NowPlayingLyricsCheck`）：
/// - 整份歌词明显不是这一首（或不是这个版本）：只看文字就能断定的那几种，见 `looksMismatched`；
/// - 整体快了或慢了：拿本机已有的这首歌的声音估（`LyricsGlobalOffsetEstimator`），见 `offsetSuggestion`。
/// 拿不准的一律不说：宁可漏掉，也不把对的歌词说成错的。
public enum LyricsPlaybackCheckPolicy {
    /// 发现对不上时怎么办。
    public enum Mode: String, CaseIterable, Sendable {
        /// 在播放页顶上问一句，点了才改。
        case ask
        /// 时间偏移直接校准，给一个撤销；整份不对的照样只是提示（换歌词要人挑）。
        case apply
        /// 不检查，也不提示。
        case off
    }

    public static let modeKey = "lyrics.playbackCheck.mode"
    public static let defaultMode: Mode = .ask

    public static func mode(rawValue: String?) -> Mode {
        rawValue.flatMap(Mode.init(rawValue:)) ?? defaultMode
    }

    /// 估出来的偏移和现在用的差不到这么多就当已经对上（三格刻度）。
    public static let minimumOffsetChange: TimeInterval = 0.3
    /// 最后一句歌词比整首歌结束还晚这么多秒：这份歌词写的是更长的另一首（或另一个版本）。
    public static let overrunTolerance: TimeInterval = 15
    /// 歌词文件头写的时长（`[length:]`）比这首歌长出这么多秒，同上。歌比歌词写的长不算：
    /// 隐藏曲目、长前奏的版本照样对得上。
    public static let declaredLengthTolerance: TimeInterval = 20
    /// 带时间的歌词少于这么多句不判断。
    static let minimumTimedLines = 4
    /// 歌短于这个不判断（铃声、片段）。
    static let minimumSongDuration: TimeInterval = 30

    /// 只看文字就能断定这份歌词多半不是这一首的。`lines` 是没按偏移挪过的那一份（已换到这一段自己的时间轴）。
    public static func looksMismatched(lines: [LyricLine], songDuration: TimeInterval) -> Bool {
        guard songDuration.isFinite, songDuration >= minimumSongDuration else { return false }
        let timed = lines.filter { $0.isSynchronized && $0.timestamp.isFinite }
        guard timed.count >= minimumTimedLines else { return false }
        if let last = timed.map(\.timestamp).max(), last > songDuration + overrunTolerance { return true }
        if let declared = declaredLength(in: lines.first?.metadataLines),
           declared - songDuration > declaredLengthTolerance { return true }
        return false
    }

    /// 自动对齐估出的偏移值不值得提：够可信、和现在用的差得够多。返回该存的偏移（按刻度取整）。
    public static func offsetSuggestion(
        estimatedDelay: TimeInterval,
        confidence: Double,
        currentDelay: TimeInterval
    ) -> TimeInterval? {
        guard estimatedDelay.isFinite, currentDelay.isFinite,
              confidence >= LyricsGlobalOffsetEstimator.minimumConfidence else { return nil }
        let suggested = LyricsTimingPolicy.delay(forTick: LyricsTimingPolicy.tickIndex(for: estimatedDelay))
        guard abs(suggested - currentDelay) >= minimumOffsetChange - 0.0001 else { return nil }
        return suggested
    }

    /// `[length: 03:45]`、`[length:225]`、`[length: 3:45.50]` 里的秒数。
    static func declaredLength(in metadata: [String]?) -> TimeInterval? {
        for raw in metadata ?? [] {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("["), line.hasSuffix("]"),
                  let colon = line.firstIndex(of: ":") else { continue }
            let key = line[line.index(after: line.startIndex)..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard key == "length" else { continue }
            let value = line[line.index(after: colon)..<line.index(before: line.endIndex)].trimmingCharacters(in: .whitespaces)
            let parts = value.split(separator: ":").map { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard !parts.isEmpty, parts.count <= 3, parts.allSatisfy({ $0 != nil }) else { continue }
            let seconds = parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
            guard seconds.isFinite, seconds > 0 else { continue }
            return seconds
        }
        return nil
    }
}

/// 检查过的歌只查一次：放过、问过、忽略过的都记下。最多记 `limit` 首，旧的先丢；只存歌的 id。
public struct LyricsPlaybackCheckLedger: Equatable, Sendable {
    public static let defaultLimit = 500
    public private(set) var songIDs: [String] // crash-pattern: allow song-id-collection-property at most `limit` (500) recently played songs
    let limit: Int

    public init(songIDs: [String] = [], limit: Int = LyricsPlaybackCheckLedger.defaultLimit) {
        self.limit = max(1, limit)
        self.songIDs = Array(songIDs.suffix(self.limit))
    }

    public func contains(_ songID: String) -> Bool { songIDs.contains(songID) }

    public mutating func record(_ songID: String) {
        songIDs.removeAll { $0 == songID }
        songIDs.append(songID)
        if songIDs.count > limit { songIDs.removeFirst(songIDs.count - limit) }
    }
}
