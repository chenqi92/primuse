import Foundation

/// 歌词页的「逐字波浪」:唱到的字被一道浪轻轻托起,唱完后半秒内落回 —— 看上去是一道浪从句首走到句尾,
/// 浪尖始终落在正在唱的那个字上。打开后取代默认的「唱过的字浮着、整句唱完再一起落回」
/// (`LyricSyllableEmphasisPolicy.rise` 与 `lineHold`);整句落回的那一下(`lineHold`)照旧乘上去,
/// 换句时不会有字悬在半空。
///
/// 时间曲线和全屏效果的逐字浪尖是同一条(`ImmersiveSyllableCrestPolicy.appearance`):开唱后 0.1 秒升满,
/// 唱完后 0.5 秒落回。升多高、放多大用歌词页原来的上浮幅度(`LyricSyllableEmphasisPolicy.raisedLiftRatio`、
/// `raisedScale`),浪尖到的位置和默认效果里唱过的字浮到的位置一样,版面留边也不用变。
///
/// US12592007:每个字的浪高、放大、亮度都一样,不看这个字唱多久 —— 没有长音加成,也没有长音多停一会儿;
/// 唱得久的字只是在被唱的那段时间里一直在浪尖上(按播放进度走),唱完和别的字一样用 0.5 秒落回。
/// 波浪下不叠加长音强调(`LyricSyllableEmphasisPolicy.sustainedEmphasis` 本身不变,默认效果里照旧用)。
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
    public static func crest(
        for syllable: LyricSyllable,
        nextSyllableStart: TimeInterval? = nil,
        at time: TimeInterval
    ) -> Double {
        let end = LyricSyllablePlaybackTimingPolicy.effectiveEnd(
            for: syllable,
            nextSyllableStart: nextSyllableStart
        )
        return ImmersiveSyllableCrestPolicy.appearance(start: syllable.start, end: end, at: time).crest
    }

    /// 一句里每个字此刻的浪高。
    public static func crests(for syllables: [LyricSyllable], at time: TimeInterval) -> [Double] {
        syllables.indices.map { index in
            crest(
                for: syllables[index],
                nextSyllableStart: syllables.indices.contains(index + 1) ? syllables[index + 1].start : nil,
                at: time
            )
        }
    }
}
