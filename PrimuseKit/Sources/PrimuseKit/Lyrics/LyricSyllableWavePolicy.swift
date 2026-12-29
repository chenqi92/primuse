import Foundation

/// 相邻字共用交界处的渐变时间窗。左右两端分别计时，快字接长音时，
/// 前一个字右边和下一个字左边仍在同一帧达到相同亮度。
public struct LyricSyllableTransition: Sendable {
    public struct Sweep: Sendable {
        public let solidEnd: Double
        public let clearStart: Double
        public let leadingOpacity: Double
        public let trailingOpacity: Double
    }

    private struct Edge: Sendable {
        let first: TimeInterval
        let last: TimeInterval

        var duration: TimeInterval { last - first }

        func opacity(at time: TimeInterval) -> Double {
            guard time > first else { return 0 }
            guard time < last else { return 1 }
            return (time - first) / duration
        }
    }

    private let entry: Edge
    private let exit: Edge
    private let settle: Edge
    private let riseStart: TimeInterval

    public static func plan(for words: [LyricSyllable], completingBy handover: TimeInterval? = nil) -> [Self] {
        guard !words.isEmpty else { return [] }
        let deadline = handover.flatMap { $0.isFinite ? $0 : nil } ?? .infinity
        // 换句最多会提前 100 ms。只在紧贴换句的部分逐渐借用这段预热时间，
        // 相邻两字共用同一个边界，快句也不会挤成同时亮起。
        func onset(_ time: TimeInterval) -> TimeInterval {
            time - min(0.10, max(0, (time - (deadline - 0.30)) * 0.5))
        }
        var windows = [Edge?](repeating: nil, count: words.count)
        for (i, word) in words.enumerated() {
            guard word.start.isFinite, word.end.isFinite else { continue }
            let next = i + 1 < words.count ? words[i + 1].start : nil
            var end = LyricSyllablePlaybackTimingPolicy.effectiveEnd(for: word, nextSyllableStart: next)
            // 另一个字已经开唱时，不把最短显示时长造成的延长当成原唱重叠。
            if let next, next > word.start { end = min(end, max(word.end, next)) }
            let start = onset(word.start)
            guard end.isFinite, start < min(end, deadline) else { continue }
            windows[i] = Edge(first: start, last: end)
            guard i > 0, let previous = windows[i - 1], end > previous.last else { continue }
            let gap = word.start - previous.last
            guard abs(gap) <= 0.10, word.start > words[i - 1].start else { continue }
            let center = onset(word.start - gap * 0.5)
            guard center > previous.first, center < min(end, deadline) else { continue }
            windows[i - 1] = Edge(first: previous.first, last: center)
            windows[i] = Edge(first: center, last: end)
        }
        var lastStart = -TimeInterval.infinity
        var lastEnd = -TimeInterval.infinity
        for i in windows.indices {
            guard let window = windows[i] else { continue }
            lastStart = max(lastStart, window.first)
            lastEnd = max(lastEnd, window.last)
            if window.last > deadline { windows[i] = Edge(first: window.first, last: deadline) }
        }
        guard lastEnd.isFinite else { return [] }
        // 先给末字留出抬升时间。正常句尾仍停留 200 ms 再落回，紧接下一句时只压缩收尾。
        let settleEnd = min(deadline, lastEnd + LyricSyllableEmphasisPolicy.settleHold
                            + LyricSyllableEmphasisPolicy.settleDuration)
        let release = min(LyricSyllableEmphasisPolicy.settleDuration, (settleEnd - lastStart) * 0.42)
        let settle = Edge(first: settleEnd - release, last: settleEnd)
        func join(at i: Int) -> Edge? {
            guard i > 0, i < windows.count, let left = windows[i - 1], let right = windows[i],
                  left.last == right.first else { return nil }
            let span = min(0.095, min(left.duration, right.duration) * 0.30)
            return Edge(first: right.first - span, last: right.first + span)
        }
        var previous: Edge?
        return words.indices.map { i in
            guard let window = windows[i] else {
                // 保留排版索引，坏时间戳只跳过这个字。
                let inactive = Edge(first: .infinity, last: .infinity)
                previous = nil
                return Self(entry: inactive, exit: inactive, settle: settle, riseStart: .infinity)
            }
            let next = join(at: i + 1)
            let feather = min(0.15, window.duration * 0.35)
            let lead = i == 0 ? min(0.10, window.duration * 0.25) * min(1, max(0, (1 - window.duration) * 2)) : 0
            let entry = previous ?? Edge(first: max(words[i].start - 0.10, window.first - lead),
                                         last: window.first + feather)
            let exit = next ?? Edge(first: window.last - feather, last: window.last)
            defer { previous = next }
            return Self(entry: entry, exit: exit, settle: settle, riseStart: previous?.first ?? window.first)
        }
    }

    public func sweep(at time: TimeInterval) -> Sweep {
        guard time.isFinite, time > entry.first else {
            return Sweep(solidEnd: 0, clearStart: 0, leadingOpacity: 0, trailingOpacity: 0)
        }
        let solid = Edge(first: entry.last, last: exit.last).opacity(at: time)
        let clear = Edge(first: entry.first, last: exit.first).opacity(at: time)
        // 拖音中段也保留可见的渐变带；接近笔画两端时收窄，交界处仍用两字共享的亮度。
        let center = (solid + clear) * 0.5
        let halfWidth = min(0.14, center, 1 - center)
        return Sweep(solidEnd: min(solid, center - halfWidth), clearStart: max(clear, center + halfWidth),
                     leadingOpacity: entry.opacity(at: time), trailingOpacity: exit.opacity(at: time))
    }

    public func lineHold(at time: TimeInterval) -> Double {
        let t = settle.opacity(at: time)
        return 1 - t * t * (3 - 2 * t)
    }

    /// 波浪和柔光各有固定的起效时长。只在赶不上换句时，让它们跟随末字提前达到峰值。
    public func emphasisTime(at time: TimeInterval, start: TimeInterval, attack: TimeInterval) -> TimeInterval {
        let shortage = start + attack - settle.first
        guard shortage > 0, riseStart.isFinite, start.isFinite else { return time }
        let lead = min(shortage, max(0, start - riseStart))
        let progress = Edge(first: start - lead, last: settle.first).opacity(at: time)
        return time + lead + (shortage - lead) * progress
    }

    /// 短字互相衔接。长音只在起止处缓动，让尾部仍有足够位移。整行落回前先抬满。
    public func rise(at time: TimeInterval, settlingWithLine: Bool = false) -> Double {
        let riseEnd = settlingWithLine ? min(exit.last, settle.first) : exit.last
        guard time.isFinite, time > riseStart else { return 0 }
        guard time < riseEnd else { return 1 }
        let duration = riseEnd - riseStart
        let p = (time - riseStart) / duration
        let ramp = min(0.5, 0.18 / duration)
        let speed = 1 / (1 - ramp)
        if p < ramp { return speed * p * p / (2 * ramp) }
        if p > 1 - ramp { return 1 - speed * (1 - p) * (1 - p) / (2 * ramp) }
        return speed * (p - ramp / 2)
    }
}

/// 歌词页的「逐字波浪」:唱到的字被一道浪轻轻托起,唱完后半秒内落回 —— 看上去是一道浪从句首走到句尾,
/// 浪尖始终落在正在唱的那个字上。打开后取代默认的「唱过的字浮着、整句唱完再一起落回」
/// (`LyricSyllableEmphasisPolicy.rise` 与 `lineHold`);整句落回的那一下(`lineHold`)照旧乘上去,
/// 换句时不会有字悬在半空。
///
/// 时间曲线和全屏效果的逐字浪尖是同一条(`ImmersiveSyllableCrestPolicy.appearance`):开唱后 0.1 秒升满,
/// 唱完后 0.5 秒落回。升多高、放多大用歌词页原来的上浮幅度(`LyricSyllableEmphasisPolicy.raisedLiftRatio`、
/// `raisedScale`),浪尖到的位置和默认效果里唱过的字浮到的位置一样,版面留边也不用变。
///
/// 上面说的是「轻快」。`LyricSyllableWaveFeel.gentle`(平缓)另有一条曲线,见 `gentleCrest`。
///
/// US12592007:每个字的浪高、放大、亮度都一样,不看这个字唱多久 —— 没有长音加成,也没有长音多停一会儿;
/// 唱得久的字只是在被唱的那段时间里一直在浪尖上(按播放进度走),唱完和别的字一样用 0.5 秒落回。
/// 波浪下不叠加长音强调(`LyricSyllableEmphasisPolicy.sustainedEmphasis` 本身不变,默认效果里照旧用)。
/// 两种起伏都守着这一条。
public enum LyricSyllableWavePolicy {
    /// 设置键,随 iCloud、设置备份与扫码直传走。默认关。
    public static let preferenceKey = "playerLyricsSyllableWave"
    public static let enabledByDefault = false

    /// 浪尖的上浮高度(相对字号),和歌词页默认的上浮同一个幅度。
    public static var liftRatio: Double { LyricSyllableEmphasisPolicy.raisedLiftRatio }
    /// 浪尖的放大比例,同上。
    public static var scaleBoost: Double { LyricSyllableEmphasisPolicy.raisedScale }

    /// 此刻做不做波浪:设置打开,而且没开「减弱动态效果」、不在低电量模式、设备没有过热。
    /// 不做的时候歌词页照旧是默认的逐字上浮(减弱动态效果时连它也没有)。
    public static func isActive(
        isEnabled: Bool,
        reduceMotion: Bool,
        isLowPowerMode: Bool,
        isThermallyConstrained: Bool
    ) -> Bool {
        isEnabled && !reduceMotion && !isLowPowerMode && !isThermallyConstrained
    }

    /// 0…1:这个字此刻被浪托起多少。字的结束时间按歌词页同一套规则推断(只记了开始时间的格式)。
    /// `previousSyllableStart` 是同一句里上一个字的开唱时间,句首的字给 nil;只有平缓的浪用得到。
    public static func crest(
        for syllable: LyricSyllable,
        previousSyllableStart: TimeInterval? = nil,
        nextSyllableStart: TimeInterval? = nil,
        feel: LyricSyllableWaveFeel = .lively,
        at time: TimeInterval
    ) -> Double {
        let end = LyricSyllablePlaybackTimingPolicy.effectiveEnd(
            for: syllable,
            nextSyllableStart: nextSyllableStart
        )
        switch feel {
        case .lively:
            return ImmersiveSyllableCrestPolicy.appearance(start: syllable.start, end: end, at: time).crest
        case .gentle:
            return gentleCrest(start: syllable.start, end: end, previousStart: previousSyllableStart, at: time)
        }
    }

    /// 一句里每个字此刻的浪高。
    public static func crests(
        for syllables: [LyricSyllable],
        feel: LyricSyllableWaveFeel = .lively,
        at time: TimeInterval
    ) -> [Double] {
        syllables.indices.map { index in
            crest(
                for: syllables[index],
                previousSyllableStart: index > 0 ? syllables[index - 1].start : nil,
                nextSyllableStart: syllables.indices.contains(index + 1) ? syllables[index + 1].start : nil,
                feel: feel,
                at: time
            )
        }
    }

    /// 平缓的浪:轮到这个字之前就开始往上走多久、开唱后多久升到顶、唱完后多久落平。
    ///
    /// 开唱后升到顶的时间比一个字最短的有效时长(`LyricSyllablePlaybackTimingPolicy.minimumTransitionDuration`)还短,
    /// 所以再短的字也在唱完之前到顶,每个字的浪一样高。
    public static let gentleLead: TimeInterval = 0.16
    public static let gentleAttack: TimeInterval = 0.16
    public static let gentleRelease: TimeInterval = 0.6

    /// 升和落都是两头慢、中间快:60 帧下每帧最多走一成半,轻快的那条开唱后第一帧就走四成。
    ///
    /// 句首的字没有上一个字带着,开唱时才起升;别的字最早从上一个字开唱时起升 —— 这一行刚亮起来的那一刻
    /// 没有哪个字已经抬着,不会跳一下。提前多少只看上一个字什么时候开唱,不看这个字自己唱多久。
    private static func gentleCrest(
        start: TimeInterval,
        end: TimeInterval,
        previousStart: TimeInterval?,
        at time: TimeInterval
    ) -> Double {
        guard start.isFinite, end.isFinite, time.isFinite else { return 0 }
        let lead = previousStart.map { min(gentleLead, max(0, start - $0)) } ?? 0
        let rise = smoothstep((time - (start - lead)) / (lead + gentleAttack))
        guard time > end else { return rise }
        return rise * (1 - smoothstep((time - end) / gentleRelease))
    }

    private static func smoothstep(_ value: Double) -> Double {
        let t = min(1, max(0, value))
        return t * t * (3 - 2 * t)
    }
}

/// 「逐字波浪」起伏的快慢。
public enum LyricSyllableWaveFeel: String, CaseIterable, Sendable {
    /// 唱到哪个字,哪个字一下浮起,唱完落回:一字一下。
    case lively
    /// 下一个字提前慢慢往上走,唱过的慢慢落下,几个字连成一道缓坡。
    case gentle

    /// 随 iCloud、设置备份与扫码直传走。
    public static let preferenceKey = "playerLyricsWaveFeel"
    public static let defaultValue = LyricSyllableWaveFeel.lively

    /// 没存过,或者存着以后版本才有的值时按默认。
    public static func resolved(rawValue: String?) -> LyricSyllableWaveFeel {
        rawValue.flatMap(LyricSyllableWaveFeel.init(rawValue:)) ?? defaultValue
    }

    /// 设置里这一档的名字(本地化键)。
    public var titleKey: String {
        switch self {
        case .lively: "player_lyrics_wave_feel_lively"
        case .gentle: "player_lyrics_wave_feel_gentle"
        }
    }
}
