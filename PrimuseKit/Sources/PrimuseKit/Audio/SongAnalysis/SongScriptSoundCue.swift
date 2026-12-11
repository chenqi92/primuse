import Foundation

/// 剧本里的声音标签：系统声音分类器（SoundAnalysis 内置的 `version1`，303 类）的结果按「角色」合并成这几项，
/// 每段一个 0…1 的置信度。Kit 不依赖 SoundAnalysis，只定类别表和汇总规则；App 那一侧把每个窗口里各类别的
/// 置信度交进来。
public enum SongScriptSoundCue: Int, CaseIterable, Sendable {
    case singing
    case drums
    case guitar
    case piano
    case strings
    case synth
    case brass
    case rain
    case thunder
    case water
    case wind
    case birds

    /// 类别表一改就加一，只作废标签。
    public static let version = 1

    /// 合并进这一项的分类器类别（取其中最大的置信度）。
    public var classifierLabels: [String] {
        switch self {
        case .singing: ["singing", "choir_singing", "rapping", "humming", "yodeling"]
        case .drums:
            ["drum", "drum_kit", "bass_drum", "snare_drum", "cymbal", "hi_hat", "percussion", "tabla", "timpani",
             "tambourine"]
        case .guitar:
            ["guitar", "electric_guitar", "acoustic_guitar", "guitar_strum", "guitar_tapping",
             "steel_guitar_slide_guitar", "plucked_string_instrument", "banjo", "mandolin", "ukulele"]
        case .piano:
            ["piano", "electric_piano", "keyboard_musical", "harpsichord", "organ", "hammond_organ", "electronic_organ"]
        case .strings: ["bowed_string_instrument", "violin_fiddle", "cello", "double_bass", "orchestra", "harp"]
        case .synth: ["synthesizer", "theremin"]
        case .brass:
            ["brass_instrument", "trumpet", "trombone", "french_horn", "saxophone", "flute", "clarinet", "oboe",
             "wind_instrument"]
        case .rain: ["rain", "raindrop", "thunderstorm"]
        case .thunder: ["thunder", "thunderstorm"]
        case .water: ["water", "stream_burbling", "ocean", "sea_waves", "waterfall"]
        case .wind: ["wind", "wind_rustling_leaves"]
        case .birds: ["bird", "bird_chirp_tweet", "bird_vocalization"]
        }
    }

    /// 段内算「有」的门槛。只用合成信号定过，偏保守（宁可当作没有），以后要拿真歌校准：
    /// 在 DEBUG 日志里看每段的标签值，对照听感调。
    public var presenceThreshold: Double {
        switch self {
        case .singing: 0.35
        case .drums, .guitar: 0.30
        case .synth: 0.25
        case .rain, .thunder: 0.30
        case .piano, .strings, .brass, .water, .wind, .birds: 0.30
        }
    }

    /// 所有要向分类器要的类别。
    public static var classifierLabels: Set<String> {
        Set(allCases.flatMap(\.classifierLabels))
    }
}

/// 分类器的一个窗口：从哪开始（相对分析起点的秒数）、多长，以及每个标签的置信度。
public struct SongScriptCueWindow: Equatable, Sendable {
    public var start: TimeInterval
    public var duration: TimeInterval
    /// 按 `SongScriptSoundCue.allCases` 的顺序，0…1。
    public var values: [Double]

    public init(start: TimeInterval, duration: TimeInterval, values: [Double]) {
        self.start = start
        self.duration = duration
        self.values = values
    }

    /// 从分类器的「类别 → 置信度」读成一个窗口：每个标签取它那几个类别里最大的。
    public init(start: TimeInterval, duration: TimeInterval, confidence: (String) -> Double?) {
        self.start = start
        self.duration = duration
        values = SongScriptSoundCue.allCases.map { cue in
            cue.classifierLabels.compactMap(confidence).map { min(max($0, 0), 1) }.max() ?? 0
        }
    }

    public var midpoint: TimeInterval { start + duration / 2 }
}

public enum SongScriptCueAggregator {
    /// 按段汇总：中点落在段内的窗口里，取每个标签较高的那一半的平均（段里大部分时间都有才算高）；
    /// 段内一个窗口都没有时用离段中点最近的窗口。`ranges` 是每段的起止（与窗口同一个时间基准）。
    public static func segmentCues(
        windows: [SongScriptCueWindow],
        ranges: [(start: TimeInterval, end: TimeInterval)]
    ) -> Data {
        let width = SongScriptSoundCue.allCases.count
        var data = Data(count: ranges.count * width)
        guard !windows.isEmpty else { return data }
        for (segment, range) in ranges.enumerated() {
            var inside = windows.filter { $0.midpoint >= range.start && $0.midpoint < range.end }
            if inside.isEmpty {
                let center = (range.start + range.end) / 2
                if let nearest = windows.min(by: { abs($0.midpoint - center) < abs($1.midpoint - center) }) {
                    inside = [nearest]
                }
            }
            for cue in 0..<width {
                let values = inside.map { $0.values.indices.contains(cue) ? $0.values[cue] : 0 }.sorted(by: >)
                let upper = values.prefix(max(1, (values.count + 1) / 2))
                let mean = upper.reduce(0, +) / Double(max(upper.count, 1))
                data[segment * width + cue] = UInt8((min(max(mean, 0), 1) * 255).rounded())
            }
        }
        return data
    }
}

public extension SongScript {
    /// 把分类器窗口按段汇总后写进剧本。`windows` 的时间相对分析起点（`startTime`）。
    mutating func attachCues(_ windows: [SongScriptCueWindow]) {
        let times = beatTimes
        guard !times.isEmpty else { return }
        let ranges = segments.map { segment -> (start: TimeInterval, end: TimeInterval) in
            let start = times[min(segment.startBeat, times.count - 1)] - startTime
            let end = segment.endBeat < times.count ? times[segment.endBeat] - startTime : endTime - startTime
            return (start, max(end, start))
        }
        cues = SongScriptCueAggregator.segmentCues(windows: windows, ranges: ranges)
        cueVersion = SongScriptSoundCue.version
    }

    /// 某一段有没有这个声音：有标签时按门槛判断，没有标签时为 nil（交回实时规则）。
    func has(_ cue: SongScriptSoundCue, segment: Int) -> Bool? {
        self.cue(cue, segment: segment).map { $0 >= cue.presenceThreshold }
    }
}
