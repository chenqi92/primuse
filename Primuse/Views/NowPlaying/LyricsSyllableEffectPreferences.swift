import SwiftUI
import PrimuseKit

/// 歌词页逐字效果的几项设置(设置 › 歌词):正在唱的字带不带柔光、要不要「逐字波浪」、波浪起伏得快还是慢。
/// iPhone、iPad 与 Mac 的歌词页读同一份;几个键都随 iCloud 同步,电视也跟着。
struct LyricsSyllableEffectPreferences: DynamicProperty {
    @AppStorage(PlayerAppearancePreferences.lyricsSyllableGlowKey)
    var glows = PlayerAppearancePreferences.lyricsSyllableGlowByDefault
    @AppStorage(LyricSyllableWavePolicy.preferenceKey)
    var wavePreference = LyricSyllableWavePolicy.enabledByDefault
    @AppStorage(LyricSyllableWaveFeel.preferenceKey)
    var waveFeelRawValue = LyricSyllableWaveFeel.defaultValue.rawValue

    /// 此刻做不做逐字波浪:设置打开,而且不在低电量模式、设备没有过热。减弱动态效果由
    /// `KaraokeLineView` 自己看;不做时歌词页照旧是默认的逐字上浮。
    var waves: Bool {
        let thermal = ProcessInfo.processInfo.thermalState
        return LyricSyllableWavePolicy.isActive(
            isEnabled: wavePreference,
            reduceMotion: false,
            isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            isThermallyConstrained: thermal == .serious || thermal == .critical
        )
    }

    var waveFeel: LyricSyllableWaveFeel { .resolved(rawValue: waveFeelRawValue) }
}
