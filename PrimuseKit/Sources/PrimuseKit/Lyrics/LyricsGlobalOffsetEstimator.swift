import Foundation

/// 「自动对齐」(播放页「歌词时间」面板):拿这首歌的人声强弱和歌词各行的时间窗比,估出整份歌词
/// 该挪多少秒。只估一个整体偏移,不动每一行之间的间隔;估不准宁可不给结果。
///
/// 做法:人声强弱先变成 0…1 的「有人在唱」曲线;歌词给出「这时候该有人唱」(行窗里是 1,行与行
/// 之间的空当是 0)和每一段开口的时刻。把歌词那条线挪 d 秒,看它和人声那条线有多像(零均值归一化
/// 相关),再加上开口时刻人声是不是正好起来;在 ±10 秒里每 0.05 秒试一个 d,取最像的那个。
public enum LyricsGlobalOffsetEstimator {
    /// 一首歌的人声强弱:每帧一个分贝值,`VocalAcousticProfile` 给的就是这个。
    public struct Envelope: Sendable {
        /// 每帧的人声频段能量(dB)。
        public var energyDB: [Float]
        /// 一帧多长(秒),一般 0.01。
        public var frameDuration: TimeInterval
        /// 底噪(dB)。
        public var noiseFloorDB: Float
        /// 第 0 帧的中心落在第几秒。
        public var firstFrameTime: TimeInterval

        public init(
            energyDB: [Float],
            frameDuration: TimeInterval,
            noiseFloorDB: Float,
            firstFrameTime: TimeInterval = 0
        ) {
            self.energyDB = energyDB
            self.frameDuration = frameDuration
            self.noiseFloorDB = noiseFloorDB
            self.firstFrameTime = firstFrameTime
        }

        public init(profile: VocalAcousticProfile) {
            self.init(
                energyDB: profile.voiceEnergyDB,
                frameDuration: profile.frameDuration,
                noiseFloorDB: profile.noiseFloorDB,
                firstFrameTime: profile.time(for: 0)
            )
        }
    }

    public struct Estimate: Equatable, Sendable {
        /// 该存的偏移:正数是歌词往后挪(歌声比歌词写的晚)。
        public var delay: TimeInterval
        /// 0…1,见 `minimumConfidence`。
        public var confidence: Double

        public init(delay: TimeInterval, confidence: Double) {
            self.delay = delay
            self.confidence = confidence
        }
    }

    /// 行数、空当太少的歌词没有可比的形状。
    static let minimumLineCount = 4
    /// 至少要有两处「停了一会儿再开口」(第一句算一处):只有一处时,任何一下响起来的鼓都像它。
    static let minimumPhraseOnsetCount = 2
    static let minimumDuration: TimeInterval = 20
    /// 人声最响处比底噪高不出这么多,就是一条平线(纯音乐、解不出人声),没法比。
    static let minimumSpanDB: Float = 9
    /// 底噪最多算到最响处往下这么多:开头结尾的数字静音不该把门槛拉到底。
    static let maximumSpanDB: Float = 45
    /// 行与行之间不到这么久的空当不算停顿(换气)。
    static let ignoredGap: TimeInterval = 0.4
    /// 停了这么久再开口的行才算一段的开头。
    static let phraseGap: TimeInterval = 0.8
    /// 「有人在唱」曲线前后各平滑这么久。
    static let smoothingRadius: TimeInterval = 0.10
    /// 看开口那一下:开口后这么久的人声减去开口前这么久的人声。
    static let onsetHalfWindow: TimeInterval = 0.3
    /// 开口那一项在总分里的分量。相关那一项的峰是个几秒宽的缓坡,靠它定不到 0.1 秒;
    /// 开口这一项只在对准的 ±0.3 秒里有值,把峰削尖。
    static let onsetWeight = 0.6
    /// 算峰比别处高出多少时,峰两边这么宽的一圈不算「别处」。
    static let peakNeighbourhood: TimeInterval = 0.5
    /// 峰上的相关系数到这个数就算形状完全对上。
    static let fullStrengthCorrelation = 0.5
    /// 峰比别处最高的地方高出这么多就算足够尖:是开口那一项满分(0.6)的一半。
    static let fullSharpnessMargin = 0.3
    /// 可信度是「形状对上了多少」和「峰有多尖」里小的那个。低于 0.5 不给结果,也就是要求峰上的
    /// 相关系数至少 0.25、峰比 ±0.5 秒以外的任何地方至少高 0.15。拿合成的歌试出来的:人声和歌词
    /// 对不上号(别的歌的歌词)时,最高的假峰可信度到过 0.35;对得上、伴奏漏进来不多的在 0.7 以上。
    /// 取中间,宁可说「听不出来」让用户去跟拍,也不把歌词挪到错的地方。
    public static let minimumConfidence = 0.5

    /// 按歌词的行估偏移。`lines` 是没挪过的那一份(已换到这一段自己的时间轴)。
    public static func estimate(
        envelope: Envelope,
        lines: [LyricLine],
        searchRange: TimeInterval = LyricsTimingPolicy.range,
        step: TimeInterval = 0.05
    ) -> Estimate? {
        estimate(
            envelope: envelope,
            windows: KaraokeLineWindowPolicy.windows(in: lines).map { (start: $0.start, end: $0.end) },
            searchRange: searchRange,
            step: step
        )
    }

    /// 歌词有没有可比的形状(行数、停顿够不够)。解码音频之前先问一句,不够就不必解了。
    public static func hasComparableStructure(lines: [LyricLine]) -> Bool {
        LyricStructure(
            windows: KaraokeLineWindowPolicy.windows(in: lines).map { (start: $0.start, end: $0.end) }
        ) != nil
    }

    /// `windows` 是每一行唱的时间窗。返回 nil:歌词没有可比的形状、人声是条平线,或者峰不够可信。
    public static func estimate(
        envelope: Envelope,
        windows: [(start: TimeInterval, end: TimeInterval)],
        searchRange: TimeInterval = LyricsTimingPolicy.range,
        step: TimeInterval = 0.05
    ) -> Estimate? {
        let frameCount = envelope.energyDB.count
        let frameDuration = envelope.frameDuration
        guard frameDuration.isFinite, frameDuration > 0,
              envelope.firstFrameTime.isFinite,
              searchRange.isFinite, searchRange > 0,
              step.isFinite, step > 0,
              Double(frameCount) * frameDuration >= minimumDuration,
              let structure = LyricStructure(windows: windows),
              let activity = vocalActivity(of: envelope) else { return nil }

        // 「有人在唱」曲线的前缀和:任何一段时间里唱了多少都是两次查表,试 401 个偏移时
        // 每个只花「段数 + 开口数」那么多步,和歌有多长无关。
        var running = [Double](repeating: 0, count: frameCount + 1)
        var squares = 0.0
        for index in 0..<frameCount {
            running[index + 1] = running[index] + activity[index]
            squares += activity[index] * activity[index]
        }
        let integral = running
        let frames = Double(frameCount)
        let mean = integral[frameCount] / frames
        let activityVariance = squares - frames * mean * mean
        // 曲线几乎不动(一直在响或一直没声),相关系数没有意义。
        guard activityVariance >= frames * 0.01 else { return nil }

        /// 第几秒落在第几帧(带小数),夹在这首歌里。
        func position(_ time: TimeInterval) -> Double {
            min(frames, max(0, (time - envelope.firstFrameTime) / frameDuration + 0.5))
        }
        /// 从头到 `point`(帧,带小数)一共唱了多少。
        func area(_ point: Double) -> Double {
            let index = min(frameCount - 1, Int(point))
            return integral[index] + (point - Double(index)) * activity[index]
        }

        let halfWindow = onsetHalfWindow / frameDuration
        let candidateCount = Int((2 * searchRange / step).rounded()) + 1
        guard candidateCount >= 3 else { return nil }
        var scores = [Double](repeating: 0, count: candidateCount)
        var correlations = [Double](repeating: 0, count: candidateCount)
        for candidate in 0..<candidateCount {
            let delay = -searchRange + Double(candidate) * step
            var cross = 0.0
            var length = 0.0
            for segment in structure.segments {
                let lower = position(segment.start + delay)
                let upper = position(segment.end + delay)
                guard upper > lower else { continue }
                cross += area(upper) - area(lower)
                length += upper - lower
            }
            // 歌词那条线只有 0 和 1,方差就是「唱的那部分」乘「不唱的那部分」。
            let expectedVariance = length - length * length / frames
            var correlation = 0.0
            if expectedVariance > frames * 0.02 {
                correlation = (cross - mean * length) / (activityVariance * expectedVariance).squareRoot()
            }
            var rise = 0.0
            for onset in structure.phraseOnsets {
                let centre = (onset + delay - envelope.firstFrameTime) / frameDuration + 0.5
                guard centre - halfWindow >= 0, centre + halfWindow <= frames else { continue }
                let middle = area(centre)
                rise += ((area(centre + halfWindow) - middle) - (middle - area(centre - halfWindow))) / halfWindow
            }
            correlations[candidate] = correlation
            scores[candidate] = correlation + onsetWeight * rise / Double(structure.phraseOnsets.count)
        }

        var best = 0
        for candidate in 1..<candidateCount where scores[candidate] > scores[best] {
            best = candidate
        }
        // 峰顶在搜索范围的边上:真正的偏移多半在范围之外,这个数不能信。
        guard best > 0, best < candidateCount - 1 else { return nil }
        let excluded = Int((peakNeighbourhood / step).rounded())
        var runnerUp = -Double.infinity
        for candidate in 0..<candidateCount where abs(candidate - best) > excluded {
            runnerUp = max(runnerUp, scores[candidate])
        }
        guard runnerUp.isFinite else { return nil }
        let strength = min(1, max(0, correlations[best] / fullStrengthCorrelation))
        let sharpness = min(1, max(0, (scores[best] - runnerUp) / fullSharpnessMargin))
        let confidence = min(strength, sharpness)
        guard confidence >= minimumConfidence else { return nil }
        let delay = ((-searchRange + Double(best) * step) * 1_000).rounded() / 1_000
        return Estimate(delay: delay == 0 ? 0 : delay, confidence: confidence)
    }

    /// 每帧 0…1 的「有人在唱」:底噪以上一段软门槛,再前后各平滑 0.1 秒。人声是条平线时返回 nil。
    static func vocalActivity(of envelope: Envelope) -> [Double]? {
        let energy = envelope.energyDB
        let sorted = energy.filter(\.isFinite).sorted()
        guard !sorted.isEmpty else { return nil }
        let peak = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        let noiseFloor = envelope.noiseFloorDB.isFinite
            ? max(envelope.noiseFloorDB, peak - maximumSpanDB)
            : peak - maximumSpanDB
        let span = peak - noiseFloor
        guard span >= minimumSpanDB else { return nil }
        // 从底噪往上 35% 处开始算有声,到 65% 处算满:中间这一段给轻声唱的地方留余地。
        let threshold = Double(noiseFloor + 0.35 * span)
        let width = Double(0.30 * span)
        let count = energy.count
        var prefix = [Double](repeating: 0, count: count + 1)
        for index in 0..<count {
            let value = energy[index]
            let raw = value.isFinite ? min(1, max(0, (Double(value) - threshold) / width)) : 0
            prefix[index + 1] = prefix[index] + raw
        }
        let radius = max(1, Int((smoothingRadius / envelope.frameDuration).rounded()))
        var smoothed = [Double](repeating: 0, count: count)
        for index in 0..<count {
            let lower = max(0, index - radius)
            let upper = min(count, index + radius + 1)
            smoothed[index] = (prefix[upper] - prefix[lower]) / Double(upper - lower)
        }
        return smoothed
    }

    /// 歌词的形状:连着唱的几行并成一段,段与段之间是停顿;停得够久的段头是「开口」。
    struct LyricStructure: Equatable {
        struct Segment: Equatable {
            var start: TimeInterval
            var end: TimeInterval
        }

        var segments: [Segment]
        var phraseOnsets: [TimeInterval]

        /// 行数或停顿不够时返回 nil。
        init?(windows: [(start: TimeInterval, end: TimeInterval)]) {
            let valid = windows
                .filter { $0.start.isFinite && $0.end.isFinite && $0.end > $0.start }
                .sorted { ($0.start, $0.end) < ($1.start, $1.end) }
            guard valid.count >= LyricsGlobalOffsetEstimator.minimumLineCount else { return nil }
            var merged: [Segment] = []
            for window in valid {
                if let last = merged.last, window.start - last.end < LyricsGlobalOffsetEstimator.ignoredGap {
                    merged[merged.count - 1].end = max(last.end, window.end)
                } else {
                    merged.append(Segment(start: window.start, end: window.end))
                }
            }
            var onsets = [merged[0].start]
            for index in 1..<merged.count
            where merged[index].start - merged[index - 1].end >= LyricsGlobalOffsetEstimator.phraseGap {
                onsets.append(merged[index].start)
            }
            guard onsets.count >= LyricsGlobalOffsetEstimator.minimumPhraseOnsetCount else { return nil }
            segments = merged
            phraseOnsets = onsets
        }
    }
}
