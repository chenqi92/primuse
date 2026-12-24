import PrimuseKit
import SwiftUI

/// 电视歌词页读的几项显示设置:逐字波浪(没开时是 nil,开着时带起伏的快慢)和行距。
/// 和 iPhone、Mac 同一份、随 iCloud 同步,在电视的「设置 › 歌词」里也能改(`TVLyricsDisplaySettingsRows`)。
struct TVLyricsDisplayPreferences: DynamicProperty {
    nonisolated static let standardRowSpacing: CGFloat = 30

    @AppStorage(LyricSyllableWavePolicy.preferenceKey)
    private var waves = LyricSyllableWavePolicy.enabledByDefault
    @AppStorage(LyricSyllableWaveFeel.preferenceKey)
    private var waveFeelRawValue = LyricSyllableWaveFeel.defaultValue.rawValue
    @AppStorage(LyricLineSpacing.preferenceKey)
    private var lineSpacingRawValue = LyricLineSpacing.defaultValue.rawValue

    var wave: LyricSyllableWaveFeel? {
        waves ? LyricSyllableWaveFeel.resolved(rawValue: waveFeelRawValue) : nil
    }

    var rowSpacing: CGFloat {
        let spacing = LyricLineSpacing.resolved(rawValue: lineSpacingRawValue)
        return CGFloat(spacing.distance(standard: Double(Self.standardRowSpacing)))
    }
}

extension TVKaraokeLine {
    /// 这个字此刻浮起多少(整句落回时一起乘下去)。默认是唱过的字浮着、整句唱完再一起落回;
    /// 打开「逐字波浪」时换成一道从句首走到句尾的浪(`LyricSyllableWavePolicy`),和 iPhone、Mac 歌词页
    /// 同一条曲线、同一个幅度,每个字一样高,不看唱多久。减弱动态效果时 `hold` 是 0,两种都不浮。
    func syllableRaise(_ syllables: [LyricSyllable], at index: Int, hold: Double) -> Double {
        guard hold > 0, syllables.indices.contains(index) else { return 0 }
        let next = syllables.indices.contains(index + 1) ? syllables[index + 1].start : nil
        guard let wave else {
            return LyricSyllableEmphasisPolicy.rise(
                for: syllables[index], nextSyllableStart: next, at: currentTime
            ) * hold
        }
        return LyricSyllableWavePolicy.crest(
            for: syllables[index],
            previousSyllableStart: index > 0 ? syllables[index - 1].start : nil,
            nextSyllableStart: next,
            feel: wave,
            at: currentTime
        ) * hold
    }
}
