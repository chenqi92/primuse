#if os(tvOS)
import PrimuseKit
import SwiftUI

/// tvOS 标准播放页歌词栏顶部的固定头栏（多语种/译文/注音切换 + 按需浮现的去胶囊只读微标）。
///
/// 单独成层后只有这一层读取 `TVInteractionClock.lastInteraction`，遥控操作与 3.5 秒自动淡出不会触发整页重排。
struct TVLyricsTopHeader: View {
    let songID: String?
    let isSpokenWord: Bool
    let showsSimulatedWordTiming: Bool
    let isSceneActive: Bool
    let clock: TVInteractionClock
    let activity: LyricsTransientHeaderActivity
    let onInteraction: () -> Void

    @AppStorage(PlayerAppearancePreferences.showsLyricsSourceKey)
    private var showsLyricsSource = PlayerAppearancePreferences.showsLyricsSourceByDefault

    var body: some View {
        let controller = TVLyricsTranslationController.shared
        let catalog = isSpokenWord ? .empty : controller.availableTrackCatalog(for: songID)
        let badgeState = LyricsInfoBadgeState.resolve(
            hasWordLevelLyrics: controller.hasWordLevelLyrics(for: songID),
            usesSimulatedWordTiming: showsSimulatedWordTiming,
            showsLyricsSource: showsLyricsSource,
            isSpokenWord: isSpokenWord,
            source: controller.lyricsSourceBadge(for: songID)
        )
        LyricsTopLeadingHeader(
            activity: activity,
            badgeState: badgeState,
            companionTracks: catalog.tracks,
            trackCatalog: catalog,
            songID: songID,
            isSceneActive: isSceneActive,
            externalWakeValue: clock.lastInteraction,
            buttonForeground: .white,
            buttonFill: .white.opacity(0.1),
            badgeForeground: .white.opacity(0.76),
            onInteraction: onInteraction
        )
    }
}

/// tvOS 歌词区的纵向渐隐遮罩：顶栏微标或轨道按钮可见时让出顶部透明带，避免歌词滑过顶栏时与文字重叠。
struct TVLyricsViewportMask: View {
    let songID: String?
    let isSpokenWord: Bool
    let showsSimulatedWordTiming: Bool
    let activity: LyricsTransientHeaderActivity

    @AppStorage(PlayerAppearancePreferences.showsLyricsSourceKey)
    private var showsLyricsSource = PlayerAppearancePreferences.showsLyricsSourceByDefault

    var body: some View {
        let controller = TVLyricsTranslationController.shared
        let catalog = isSpokenWord ? .empty : controller.availableTrackCatalog(for: songID)
        let hasCompanionControls = catalog.hasReplacementTracks
            || catalog.tracks.contains(.translation) || catalog.hasSubtitleTracks
            || catalog.tracks.contains(.romanization) || catalog.hasTransliteration
        let badgeState = LyricsInfoBadgeState.resolve(
            hasWordLevelLyrics: controller.hasWordLevelLyrics(for: songID),
            usesSimulatedWordTiming: showsSimulatedWordTiming,
            showsLyricsSource: showsLyricsSource,
            isSpokenWord: isSpokenWord,
            source: controller.lyricsSourceBadge(for: songID)
        )
        LyricsAdaptiveTopClearMask(
            activity: activity,
            badgeState: badgeState,
            hasPersistentTopControls: hasCompanionControls,
            reservedTopHeight: 60,
            topFadeRatio: 0.14,
            bottomFadeRatio: 0.16
        )
    }
}
#endif
