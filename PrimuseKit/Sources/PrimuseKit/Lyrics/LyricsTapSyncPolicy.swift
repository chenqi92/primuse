import Foundation

/// 「跟拍校准」(播放页「歌词时间」面板):摆出后面的一句歌词,用户在唱到这一句的那一下点一下。
/// 点的那一刻的播放时间减去这一句自己写的时间,就是这首歌该挪的秒数(正数是歌词往后挪)。
///
/// 这里只管选哪一句、算挪多少。进来的歌词是没按偏移挪过的那一份(已换到这一段自己的时间轴),
/// 所以结果和面板上现在挪了多少无关,挪得再离谱也能一下点回来。
public enum LyricsTapSyncPolicy {
    /// 摆出来的那一句至少排在这么久之后:来得及看清是哪一句。
    public static let leadTime: TimeInterval = 3
    /// 过了这一句写的时间这么久还没点,就换下一句。刻度尺最多挪 10 秒:歌词写早了 10 秒时,
    /// 这一句要到它写的时间之后 10 秒才唱到,再留 2 秒反应。
    public static let expiry: TimeInterval = 12

    /// 等着用户点的那一句。
    public struct Target: Equatable, Sendable {
        public var lineID: String
        public var text: String
        /// 这一句没挪过的时间。
        public var timestamp: TimeInterval
        /// 选中它那一刻的播放时间。进度往回拖到这之前,这一句就离得太远了,重新选。
        public var chosenAt: TimeInterval

        public init(lineID: String, text: String, timestamp: TimeInterval, chosenAt: TimeInterval) {
            self.lineID = lineID
            self.text = text
            self.timestamp = timestamp
            self.chosenAt = chosenAt
        }
    }

    /// 写的时间不早于「现在 + `leadTime`」的第一句带时间、有字的歌词;后面没有了返回 nil。
    public static func nextTarget(
        in lines: [LyricLine],
        playbackTime: TimeInterval,
        leadTime: TimeInterval = LyricsTapSyncPolicy.leadTime
    ) -> Target? {
        guard playbackTime.isFinite else { return nil }
        return firstTarget(in: lines, notBefore: playbackTime + leadTime, chosenAt: playbackTime)
    }

    /// 面板开着的时候隔一会儿问一次:摆着的那一句还作数就留着(用户正等着它),否则换一句。
    /// 不作数是指:播放已经过了它写的时间 `expiry` 那么久、进度拖回到选它之前、或者歌词换了一份。
    public static func target(
        keeping current: Target?,
        in lines: [LyricLine],
        playbackTime: TimeInterval
    ) -> Target? {
        guard playbackTime.isFinite else { return nil }
        if let current,
           playbackTime <= current.timestamp + expiry,
           playbackTime >= current.chosenAt - 1 {
            var correction: String?
            for line in lines where line.id == current.lineID && line.timestamp == current.timestamp && isUsable(line) {
                let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if text == current.text { return current }
                if correction == nil { correction = text }
            }
            if let correction {
                var refreshed = current
                refreshed.text = correction
                return refreshed
            }
        }
        return nextTarget(in: lines, playbackTime: playbackTime)
    }

    /// 「换一句」:摆着的这一句已经唱过去了(歌词比歌声晚得多的时候会这样),换成它后面的一句。
    /// 后面没有了返回 nil,调用方留着原来那一句。
    public static func target(
        after current: Target,
        in lines: [LyricLine],
        playbackTime: TimeInterval
    ) -> Target? {
        guard playbackTime.isFinite else { return nil }
        // 同一时间戳上还会有译文行,往后至少错开一点才算下一句。
        let later = current.timestamp + 0.05
        return firstTarget(in: lines, notBefore: max(later, playbackTime + leadTime), chosenAt: playbackTime)
    }

    /// 在 `playbackTime` 点下去时该存的偏移:取到 0.1 秒,夹在刻度尺范围里。
    public static func delay(tappedAt playbackTime: TimeInterval, target: Target) -> TimeInterval? {
        guard playbackTime.isFinite, target.timestamp.isFinite else { return nil }
        return LyricsTimingPolicy.delay(
            forTick: LyricsTimingPolicy.tickIndex(for: playbackTime - target.timestamp)
        )
    }

    /// 这份歌词里有没有能拿来跟拍、对齐的行:带时间、有字。
    public static func isUsable(_ line: LyricLine) -> Bool {
        line.isSynchronized
            && line.timestamp.isFinite
            && !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func firstTarget(
        in lines: [LyricLine],
        notBefore earliest: TimeInterval,
        chosenAt: TimeInterval
    ) -> Target? {
        var best: LyricLine?
        // 歌词一般按时间排好,但对唱、合并过的文档不保证,取时间最早的那一句。
        for line in lines where isUsable(line) && line.timestamp >= earliest {
            if let found = best, found.timestamp <= line.timestamp { continue }
            best = line
        }
        guard let best else { return nil }
        return Target(
            lineID: best.id,
            text: best.text.trimmingCharacters(in: .whitespacesAndNewlines),
            timestamp: best.timestamp,
            chosenAt: chosenAt
        )
    }
}
