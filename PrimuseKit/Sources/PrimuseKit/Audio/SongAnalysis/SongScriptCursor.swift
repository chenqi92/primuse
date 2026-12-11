import Foundation

/// 解包好的剧本，只读，多处共用一份（全屏效果、以后的触感）。解包在主线程之外做。
public final class SongScriptTimeline: Sendable {
    public let script: SongScript
    /// 缓存键：同一首歌、同一个分析区间才算同一份。
    public let identity: String
    public let beatTimes: [Double]
    public let loudness: [Float]
    /// 每段起点的拍号与时间。
    public let segmentStarts: [Int]
    /// 每段是不是高潮。
    public let climaxSegments: [Bool]
    /// 按起点排好的高潮：起点拍号与蓄力起点拍号。
    public let climaxes: [(start: Int, buildStart: Int)]

    public init?(script: SongScript, identity: String) {
        guard script.isConsistent else { return nil }
        self.script = script
        self.identity = identity
        beatTimes = script.beatTimes
        loudness = script.beatLoudness
        segmentStarts = script.segments.map(\.startBeat)
        var flags = [Bool](repeating: false, count: script.segments.count)
        for climax in script.climaxes { flags[climax.segment] = true }
        climaxSegments = flags
        climaxes = script.climaxes
            .map { (start: script.segments[$0.segment].startBeat, buildStart: $0.buildStartBeat) }
            .sorted { $0.start < $1.start }
    }

    public var segments: [SongScriptSegment] { script.segments }
    public var beatsPerBar: Int { script.beatsPerBar }

    public var averagePeriod: TimeInterval {
        guard let first = beatTimes.first, let last = beatTimes.last, beatTimes.count > 1 else { return 0.5 }
        return (last - first) / Double(beatTimes.count - 1)
    }

    /// 这一拍属于哪一段（二分）。
    public func segment(ofBeat beat: Int) -> Int {
        var low = 0
        var high = segmentStarts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if segmentStarts[middle] <= beat { low = middle } else { high = middle - 1 }
        }
        return low
    }

    /// `time` 之前（含）最后一拍的拍号，第一拍之前是 -1（二分）。
    public func beat(at time: TimeInterval) -> Int {
        var low = 0
        var high = beatTimes.count
        while low < high {
            let middle = (low + high) / 2
            if beatTimes[middle] <= time { low = middle + 1 } else { high = middle }
        }
        return low - 1
    }

    /// 某一拍在小节里是第几拍（0 是强拍）。
    public func beatInBar(_ beat: Int) -> Int {
        let bar = script.beatsPerBar
        return ((beat - script.downbeatPhase) % bar + bar) % bar
    }

    /// 某一拍在第几小节（第一个强拍之前的弱起是 -1 小节）。
    public func barIndex(_ beat: Int) -> Int {
        let offset = beat - script.downbeatPhase
        let bar = script.beatsPerBar
        return offset >= 0 ? offset / bar : -((-offset + bar - 1) / bar)
    }
}

/// 某一刻在剧本里的位置。
public struct SongScriptPosition: Equatable, Sendable {
    /// 第一拍之前是 -1。
    public var beatIndex: Int
    /// 拍内相位 0..<1。
    public var beatPhase: Double
    public var beatPeriod: TimeInterval
    /// 0 是强拍。
    public var beatInBar: Int
    public var barIndex: Int
    /// 按小节补齐的累计拍号：每小节占 4 个号，强拍总落在 4 的倍数上（3/4 拍每小节空一个号）。
    /// 表演层按拍号奇偶、四拍一循环做动作，用它不会因为弱起或 3/4 拍错位。
    public var alignedBeat: Int
    public var segmentIndex: Int
    /// 离下一段还有几拍；最后一段为 nil。
    public var beatsToNextSegment: Int?
    /// 离下一次高潮还有几拍；后面没有高潮为 nil。
    public var beatsToNextClimax: Int?
    /// 在蓄力区间里时 0…1。
    public var buildProgress: Double?
    /// 当前拍与下一拍的响度分位插值（0…1）。
    public var loudness: Double
    /// 上次推进以来跨过了拍点 / 强拍 / 段落起点（拖动不算跨过）。
    public var crossedBeat: Bool
    public var crossedDownbeat: Bool
    public var crossedSegment: Bool
}

/// 按播放时间查剧本的游标。顺序推进时每帧只往后挪零到一步（摊还 O(1)）；往回或往前跳超过 2 秒时二分。
public struct SongScriptCursor: Sendable {
    public static let jumpThreshold: TimeInterval = 2

    public let timeline: SongScriptTimeline
    private var beat = -1
    private var segment = 0
    private var nextClimax = 0
    private var lastTime: TimeInterval?
    /// 推进时挪过的步数（测试用来确认是摊还常数）。
    public private(set) var steps = 0

    public init(timeline: SongScriptTimeline) {
        self.timeline = timeline
    }

    public mutating func advance(to time: TimeInterval) -> SongScriptPosition {
        let times = timeline.beatTimes
        let starts = timeline.segmentStarts
        let climaxes = timeline.climaxes
        let previousBeat = beat
        let previousSegment = segment
        let jumped = lastTime.map { time < $0 - 1e-6 || time > $0 + Self.jumpThreshold } ?? true
        lastTime = time
        if jumped {
            beat = timeline.beat(at: time)
            segment = timeline.segment(ofBeat: max(beat, 0))
            var low = 0
            var high = climaxes.count
            while low < high {
                let middle = (low + high) / 2
                if climaxes[middle].start <= beat { low = middle + 1 } else { high = middle }
            }
            nextClimax = low
        } else {
            while beat + 1 < times.count, times[beat + 1] <= time {
                beat += 1
                steps += 1
            }
            while segment + 1 < starts.count, starts[segment + 1] <= beat {
                segment += 1
                steps += 1
            }
            while nextClimax < climaxes.count, climaxes[nextClimax].start <= beat {
                nextClimax += 1
                steps += 1
            }
        }

        let period: TimeInterval
        let phase: Double
        if beat < 0 {
            period = times.count > 1 ? times[1] - times[0] : timeline.averagePeriod
            let ahead = (times.first ?? 0) - time
            let fraction = ahead / max(period, 1e-3)
            phase = 1 - (fraction - fraction.rounded(.down))
        } else if beat + 1 < times.count {
            period = times[beat + 1] - times[beat]
            phase = (time - times[beat]) / max(period, 1e-3)
        } else {
            period = beat > 0 ? times[beat] - times[beat - 1] : timeline.averagePeriod
            let elapsed = (time - times[beat]) / max(period, 1e-3)
            phase = elapsed - elapsed.rounded(.down)
        }
        let clampedBeat = max(beat, 0)
        let inBar = timeline.beatInBar(beat)
        let bar = timeline.barIndex(beat)
        let loudness: Double
        if timeline.loudness.isEmpty {
            loudness = 0
        } else if beat + 1 < timeline.loudness.count, beat >= 0 {
            let fraction = min(max(phase, 0), 1)
            loudness = Double(timeline.loudness[beat]) * (1 - fraction) + Double(timeline.loudness[beat + 1]) * fraction
        } else {
            loudness = Double(timeline.loudness[min(clampedBeat, timeline.loudness.count - 1)])
        }
        var buildProgress: Double?
        var beatsToClimax: Int?
        if nextClimax < climaxes.count {
            let climax = climaxes[nextClimax]
            beatsToClimax = climax.start - beat
            if beat >= climax.buildStart, climax.start > climax.buildStart {
                let progress = (Double(beat - climax.buildStart) + min(max(phase, 0), 1))
                    / Double(climax.start - climax.buildStart)
                buildProgress = min(max(progress, 0), 1)
            }
        }
        let crossedBeat = !jumped && beat > previousBeat
        var crossedDownbeat = false
        if crossedBeat {
            for crossed in (previousBeat + 1)...beat where timeline.beatInBar(crossed) == 0 { crossedDownbeat = true }
        }
        return SongScriptPosition(
            beatIndex: beat,
            beatPhase: min(max(phase, 0), 0.999_999),
            beatPeriod: period,
            beatInBar: inBar,
            barIndex: bar,
            alignedBeat: (bar + 1) * 4 + inBar,
            segmentIndex: segment,
            beatsToNextSegment: segment + 1 < starts.count ? starts[segment + 1] - beat : nil,
            beatsToNextClimax: beatsToClimax,
            buildProgress: buildProgress,
            loudness: loudness,
            crossedBeat: crossedBeat,
            crossedDownbeat: crossedDownbeat,
            crossedSegment: !jumped && segment != previousSegment
        )
    }
}
