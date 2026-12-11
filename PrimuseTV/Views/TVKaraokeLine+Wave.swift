import PrimuseKit
import SwiftUI

extension TVKaraokeLine {
    /// 这个字此刻浮起多少(整句落回时一起乘下去)。默认是唱过的字浮着、整句唱完再一起落回;
    /// 打开「逐字波浪」时换成一道从句首走到句尾的浪(`LyricSyllableWavePolicy`),和 iPhone、Mac 歌词页
    /// 同一条曲线、同一个幅度,每个字一样高,不看唱多久。减弱动态效果时 `hold` 是 0,两种都不浮。
    func syllableRaise(_ syllables: [LyricSyllable], at index: Int, hold: Double) -> Double {
        guard hold > 0, syllables.indices.contains(index) else { return 0 }
        let next = syllables.indices.contains(index + 1) ? syllables[index + 1].start : nil
        let rise = wavesSyllables
            ? LyricSyllableWavePolicy.crest(for: syllables[index], nextSyllableStart: next, at: currentTime)
            : LyricSyllableEmphasisPolicy.rise(for: syllables[index], nextSyllableStart: next, at: currentTime)
        return rise * hold
    }
}
